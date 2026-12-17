// SPDX-License-Identifier: Apache-2.0

#![allow(dead_code)]

mod direct {
    use std::ffi::{CStr, CString};
    use std::os::raw::c_char;

    pub struct TwinleafRuntime {
        command_tx: Sender<ClientCommand>,
        thread: Option<thread::JoinHandle<()>>,
    }

    use std::sync::atomic::{AtomicUsize, Ordering};
    use twinleaf::proxy::{HostOptions, Proxy};

    /// The proxy this app hosts itself, shared by every runtime in the process.
    /// If the library embedded one instead, it would outlive every window and
    /// keep the proxy port and the serial ports held after the last window closed.
    static APP_PROXY: Mutex<Option<Proxy>> = Mutex::new(None);
    /// Runtimes alive in this process. The app's proxy stops with the last one.
    static LIVE_RUNTIMES: AtomicUsize = AtomicUsize::new(0);

    /// Hosts the app's proxy on the default port, unless a proxy already serves
    /// the machine. Connections then go through that proxy.
    fn host_app_proxy() {
        let mut hosted = APP_PROXY
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if hosted.is_some() {
            return;
        }
        let options = HostOptions {
            name: "Twinleaf (embedded)".to_string(),
            ..HostOptions::default()
        };
        match Proxy::host(options) {
            Ok(proxy) => *hosted = Some(proxy),
            Err(error) if error.kind() == std::io::ErrorKind::AddrInUse => {}
            Err(error) => log::warn!("the app could not host its proxy: {error}"),
        }
    }

    /// Stops the app's proxy, if this process hosts one and no runtime is
    /// left, and waits until it has released its devices.
    fn stop_app_proxy() {
        let mut hosted = APP_PROXY
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        // A window opened since the last runtime went keeps the proxy.
        if LIVE_RUNTIMES.load(Ordering::SeqCst) > 0 {
            return;
        }
        // Dropping a proxy stops it and waits for it, so no device is still held
        // when the caller goes on. The lock is held throughout, so a runtime that
        // hosts a proxy meanwhile waits for this stop to finish.
        drop(hosted.take());
    }

    /// The clients of the app's proxy that are not this process, as the JSON
    /// of a list of `{"name": "tio", "pid": 1234, "peer": "127.0.0.1:50000",
    /// "target": "default"}`, where a field the client did not give is null.
    /// Null if this process hosts no proxy. A proxy that is starting or
    /// stopping has none. Free the result with `twinleaf_string_free`.
    #[no_mangle]
    pub extern "C" fn twinleaf_app_proxy_outside_clients() -> *mut c_char {
        // Not waited for: hosting and stopping hold the lock for a while, and
        // the caller is the main thread.
        let hosted = match APP_PROXY.try_lock() {
            Ok(hosted) => hosted,
            Err(std::sync::TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
            Err(std::sync::TryLockError::WouldBlock) => {
                return CString::new("[]").map_or(std::ptr::null_mut(), CString::into_raw)
            }
        };
        let Some(proxy) = hosted.as_ref() else {
            return std::ptr::null_mut();
        };
        let outside: Vec<Value> = proxy
            .clients()
            .into_iter()
            .filter(|client| !client.own_process)
            .map(|client| {
                json!({
                    "name": client.name,
                    "pid": client.pid,
                    "peer": client.peer.to_string(),
                    "target": client.target,
                })
            })
            .collect();
        serde_json::to_string(&outside)
            .ok()
            .and_then(|json| CString::new(json).ok())
            .map_or(std::ptr::null_mut(), CString::into_raw)
    }

    #[repr(C)]
    pub struct FfiRpcArg {
        tag: u8,
        bool_value: u8,
        int_value: i64,
        uint_value: u64,
        double_value: f64,
        string_value: *const c_char,
    }

    #[no_mangle]
    pub extern "C" fn twinleaf_runtime_create(
        callback: Option<EventCallback>,
        context: usize,
    ) -> *mut TwinleafRuntime {
        let Some(callback) = callback else {
            return std::ptr::null_mut();
        };

        let emitter = Emitter::callback(callback, context);
        install_bridge_logger(&emitter);
        emitter.status("ready", "Twinleaf Rust core ready");

        let (command_tx, command_rx) = flume::unbounded::<ClientCommand>();
        let runtime_emitter = emitter.clone();
        // Counted before its thread hosts, so a stop under way keeps the proxy.
        LIVE_RUNTIMES.fetch_add(1, Ordering::SeqCst);
        // The runtime thread hosts the app's proxy before it takes its first
        // command, so `create` returns at once: hosting waits for the proxy to
        // accept clients, which the caller, often the main thread, must not do.
        let thread = match thread::Builder::new()
            .name("twinleaf-runtime".into())
            .spawn(move || {
                host_app_proxy();
                run_direct_runtime(command_rx, runtime_emitter)
            }) {
            Ok(thread) => thread,
            Err(err) => {
                emitter.error(format!("Failed to start Twinleaf runtime thread: {err}"));
                if LIVE_RUNTIMES.fetch_sub(1, Ordering::SeqCst) == 1 {
                    stop_app_proxy();
                }
                return std::ptr::null_mut();
            }
        };

        Box::into_raw(Box::new(TwinleafRuntime {
            command_tx,
            thread: Some(thread),
        }))
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_destroy(runtime: *mut TwinleafRuntime) {
        if runtime.is_null() {
            return;
        }

        let mut runtime = Box::from_raw(runtime);
        let _ = runtime.command_tx.send(ClientCommand::Shutdown);
        if let Some(thread) = runtime.thread.take() {
            let _ = thread.join();
        }
        if LIVE_RUNTIMES.fetch_sub(1, Ordering::SeqCst) == 1 {
            stop_app_proxy();
        }
    }

    /// Start (`active != 0`) or stop live device discovery. While active, the
    /// runtime pushes a `deviceList` event whenever the set of reachable
    /// devices changes; `include_all` also surfaces unrecognized serial ports.
    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_set_discovery(
        runtime: *mut TwinleafRuntime,
        active: u8,
        include_all: u8,
    ) {
        send_runtime_command(
            runtime,
            ClientCommand::SetDiscovery {
                active: active != 0,
                include_all: Some(include_all != 0),
            },
        );
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_connect(
        runtime: *mut TwinleafRuntime,
        url: *const c_char,
        route: *const c_char,
        log_path: *const c_char,
    ) {
        let Some(url) = c_string(url) else {
            return;
        };
        send_runtime_command(
            runtime,
            // A session with a signal graph is started through
            // `twinleaf_runtime_send_command_json`, which carries its text.
            ClientCommand::Connect {
                url,
                route: c_string(route),
                log_path: c_string(log_path),
                spec: None,
            },
        );
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_open_log(
        runtime: *mut TwinleafRuntime,
        path: *const c_char,
    ) {
        let Some(path) = c_string(path) else {
            return;
        };
        send_runtime_command(runtime, ClientCommand::OpenLog { path });
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_export_log(
        runtime: *mut TwinleafRuntime,
        request_id: *const c_char,
        source_path: *const c_char,
        output_path: *const c_char,
        format: u8,
    ) {
        let (Some(request_id), Some(source_path), Some(output_path)) = (
            c_string(request_id),
            c_string(source_path),
            c_string(output_path),
        ) else {
            return;
        };

        send_runtime_command(
            runtime,
            ClientCommand::ExportLog {
                request_id,
                source_path,
                output_path,
                format: export_format_from_code(format),
            },
        );
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_disconnect(runtime: *mut TwinleafRuntime) {
        send_runtime_command(runtime, ClientCommand::Disconnect);
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_check_upgrade(runtime: *mut TwinleafRuntime) {
        send_runtime_command(runtime, ClientCommand::CheckUpgrade);
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_perform_upgrade(
        runtime: *mut TwinleafRuntime,
        route: *const c_char,
    ) {
        let Some(route) = c_string(route) else {
            return;
        };
        send_runtime_command(runtime, ClientCommand::PerformUpgrade { route });
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_set_logging(
        runtime: *mut TwinleafRuntime,
        enabled: u8,
        log_path: *const c_char,
    ) {
        send_runtime_command(
            runtime,
            ClientCommand::SetLogging {
                enabled: enabled != 0,
                log_path: c_string(log_path),
            },
        );
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_set_playback(
        runtime: *mut TwinleafRuntime,
        position: f64,
    ) {
        send_runtime_command(runtime, ClientCommand::SetPlayback { position });
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_copy_view_data(
        runtime: *mut TwinleafRuntime,
        request_id: *const c_char,
        pane_id: usize,
        has_viewport_end: u8,
        viewport_end: f64,
    ) {
        let Some(request_id) = c_string(request_id) else {
            return;
        };
        send_runtime_command(
            runtime,
            ClientCommand::CopyViewData {
                request_id,
                pane_id: Some(pane_id),
                viewport_end: (has_viewport_end != 0).then_some(viewport_end),
            },
        );
    }

    /// Reads the text of a signal graph and returns, as JSON, what an editor
    /// needs to know about it: how to colour it, what is wrong with it, the
    /// graph it describes and where each node is written. See
    /// `twinleaf_dsp::lang::outline`. It needs no runtime, and offsets count
    /// UTF-16 code units, as a text view does.
    ///
    /// `streams` is what the session's sensors have to read, as the JSON of
    /// a list of `{"route": "/0", "name": "field", "rate": 1000, "columns":
    /// [{"name": "x", "unit": "nT"}]}`. A source then takes from its stream
    /// whatever it does not state, so `source a = field` checks. Null, or
    /// text that is not such a list, means there is no device to ask, and a
    /// source must state its own rate and channels.
    ///
    /// The result is freed with `twinleaf_string_free`. Null if `text` is
    /// null or not UTF-8.
    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_spec_outline(
        text: *const c_char,
        streams: *const c_char,
    ) -> *mut c_char {
        let Some(text) = c_string(text) else {
            return std::ptr::null_mut();
        };
        let streams = c_string(streams).and_then(|json| known_streams(&json));
        let outline = std::panic::catch_unwind(|| {
            twinleaf_dsp::lang::outline::outline_in(&text, streams.as_ref())
        });
        outline
            .ok()
            .and_then(|outline| serde_json::to_string(&outline).ok())
            .and_then(|json| CString::new(json).ok())
            .map_or(std::ptr::null_mut(), CString::into_raw)
    }

    /// Frees a string this library returned.
    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_string_free(text: *mut c_char) {
        if !text.is_null() {
            drop(CString::from_raw(text));
        }
    }

    /// Structured commands cross the boundary as a JSON `ClientCommand`.
    ///
    /// Commands whose payload is a list of records (plot panes, active
    /// columns, derived channels) used to be marshalled as a dozen parallel
    /// C arrays, which meant every new field cost another array on both
    /// sides. `ClientCommand` already derives `Deserialize`, so encoding the
    /// command on the Swift side is both less code and immune to the arrays
    /// silently falling out of step.
    ///
    /// Returns false if the pointer is null or the payload does not parse.
    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_send_command_json(
        runtime: *mut TwinleafRuntime,
        json: *const c_char,
    ) -> bool {
        let Some(text) = c_string(json) else {
            return false;
        };

        match serde_json::from_str::<ClientCommand>(&text) {
            Ok(command) => {
                send_runtime_command(runtime, command);
                true
            }
            Err(_) => false,
        }
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_call_rpc(
        runtime: *mut TwinleafRuntime,
        request_id: *const c_char,
        route: *const c_char,
        name: *const c_char,
        arg_json: *const c_char,
    ) {
        let (Some(request_id), Some(route), Some(name)) =
            (c_string(request_id), c_string(route), c_string(name))
        else {
            return;
        };

        send_runtime_command(
            runtime,
            ClientCommand::CallRpc {
                request_id,
                route,
                name,
                arg: json_arg(arg_json),
            },
        );
    }

    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_call_rpc_value(
        runtime: *mut TwinleafRuntime,
        request_id: *const c_char,
        route: *const c_char,
        name: *const c_char,
        arg: *const FfiRpcArg,
    ) {
        let (Some(request_id), Some(route), Some(name)) =
            (c_string(request_id), c_string(route), c_string(name))
        else {
            return;
        };

        send_runtime_command(
            runtime,
            ClientCommand::CallRpc {
                request_id,
                route,
                name,
                arg: ffi_rpc_arg(arg),
            },
        );
    }

    /// Hands the runtime packets of the shared session it is viewing, as whole
    /// packets in wire form. They are ignored unless a remote session, started
    /// with the `connectRemote` command, is running.
    #[no_mangle]
    pub unsafe extern "C" fn twinleaf_runtime_remote_ingest(
        runtime: *mut TwinleafRuntime,
        data: *const u8,
        len: usize,
    ) {
        if data.is_null() || len == 0 {
            return;
        }
        let data = std::slice::from_raw_parts(data, len).to_vec();
        send_runtime_command(runtime, ClientCommand::RemoteIngest { data });
    }

    fn run_direct_runtime(command_rx: Receiver<ClientCommand>, emitter: Emitter) {
        let mut session: Option<(Sender<SessionCommand>, thread::JoinHandle<()>)> = None;
        let mut playback: Option<PlaybackSession> = None;
        let mut discovery_hub: Option<DiscoveryHubHandle> = None;

        while let Ok(command) = command_rx.recv() {
            match command {
                ClientCommand::SetDiscovery {
                    active,
                    include_all,
                } => {
                    discovery_hub = active.then(|| {
                        spawn_discovery_hub(include_all.unwrap_or(false), emitter.clone())
                    });
                }
                ClientCommand::Connect {
                    url,
                    route,
                    log_path,
                    spec,
                } => {
                    emitter.debug(format!("direct connect command received for {url}"));
                    stop_direct_session(&mut session);
                    playback = None;
                    let (tx, rx) = flume::unbounded();
                    let session_emitter = emitter.clone();
                    let handle = match thread::Builder::new()
                        .name("twinleaf-session".into())
                        .spawn(move || run_session(url, route, log_path, spec, rx, session_emitter))
                    {
                        Ok(handle) => handle,
                        Err(err) => {
                            emitter.error(format!("Failed to start session thread: {err}"));
                            continue;
                        }
                    };
                    session = Some((tx, handle));
                }
                ClientCommand::SetLogging { enabled, log_path } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetLogging { enabled, log_path });
                    } else {
                        emitter.debug("direct logging change ignored; no active streaming session");
                    }
                }
                ClientCommand::OpenLog { path } => {
                    emitter.debug(format!("direct openLog command received for {path}"));
                    stop_direct_session(&mut session);
                    match load_log_file(&path, &emitter) {
                        Ok(session_state) => {
                            emitter.status("inspection", format!("Opened log file {path}"));
                            emitter.emit(&json!({
                                "type": "metadata",
                                "devices": &session_state.devices
                            }));
                            session_state.emit_state(&emitter);
                            session_state.emit_plot(&emitter);
                            session_state.emit_stream_values(&emitter);
                            playback = Some(session_state);
                        }
                        Err(err) => {
                            playback = None;
                            emitter.error(format!("Failed to open log file: {err}"));
                        }
                    }
                }
                ClientCommand::ExportLog {
                    request_id,
                    source_path,
                    output_path,
                    format,
                } => {
                    emitter.status(
                        "exporting",
                        format!("Exporting {} as {:?}", source_path, format),
                    );
                    let result = export_log_file(&source_path, &output_path, format, &emitter);
                    emit_export_result(&emitter, request_id, output_path, format, result);
                }
                ClientCommand::Disconnect => {
                    emitter.debug("direct disconnect command received");
                    stop_direct_session(&mut session);
                    playback = None;
                    emitter.status("disconnected", "Disconnected");
                }
                ClientCommand::SetPlayback { position } => {
                    if let Some(playback) = playback.as_mut() {
                        playback.set_position(position);
                        playback.emit_state(&emitter);
                        playback.emit_plot(&emitter);
                        playback.emit_stream_values(&emitter);
                    }
                }
                ClientCommand::CopyViewData {
                    request_id,
                    pane_id,
                    viewport_end,
                } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::CopyViewData {
                            request_id,
                            pane_id,
                            viewport_end,
                        });
                    } else if let Some(playback) = playback.as_mut() {
                        let end = viewport_end.unwrap_or(playback.position);
                        let pane = playback
                            .plot_panes
                            .iter()
                            .find(|pane| Some(pane.id) == pane_id)
                            .or_else(|| playback.plot_panes.first());
                        let (columns, view) = pane
                            .map(|pane| (pane_columns_set(pane), pane.view.clone()))
                            .unwrap_or_else(|| {
                                (playback.active_columns.clone(), playback.view.clone())
                            });
                        let text = build_view_data_tsv(
                            &playback.column_states,
                            &columns,
                            &view,
                            Some(playback.clamp_position(end)),
                        );
                        emit_view_data(&emitter, request_id, Ok(text));
                    } else {
                        emit_view_data(
                            &emitter,
                            request_id,
                            Err("No active data view".to_string()),
                        );
                    }
                }
                ClientCommand::SetActiveColumns { columns } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetActiveColumns(columns));
                    } else if let Some(playback) = playback.as_mut() {
                        playback.set_active_columns(columns);
                        emit_active_columns(&emitter, &playback.active_columns);
                        playback.emit_plot(&emitter);
                        playback.emit_stream_values(&emitter);
                    }
                }
                ClientCommand::SetPlotPanes { panes } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetPlotPanes(panes));
                    } else if let Some(playback) = playback.as_mut() {
                        playback.set_plot_panes(panes);
                        emit_active_columns(&emitter, &playback.active_columns);
                        playback.emit_state(&emitter);
                        playback.emit_plot(&emitter);
                        playback.emit_stream_values(&emitter);
                    }
                }
                ClientCommand::SetDerivedChannels { channels } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetDerivedChannels(channels));
                    } else if let Some(playback) = playback.as_mut() {
                        playback.set_derived_channels(channels);
                        playback.emit_plot(&emitter);
                        playback.emit_stream_values(&emitter);
                    }
                }
                ClientCommand::SetView { view } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetView(view));
                    } else if let Some(playback) = playback.as_mut() {
                        playback.set_view(view);
                        playback.emit_state(&emitter);
                        playback.emit_plot(&emitter);
                        playback.emit_stream_values(&emitter);
                    }
                }
                ClientCommand::CallRpc {
                    request_id,
                    route,
                    name,
                    arg,
                } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::CallRpc {
                            request_id,
                            route,
                            name,
                            arg,
                        });
                    }
                }
                ClientCommand::CallRawRpc {
                    request_id,
                    route,
                    name,
                    arg_hex,
                } => {
                    let answer_id = request_id.clone();
                    let sent = session.as_ref().is_some_and(|(tx, _)| {
                        tx.send(SessionCommand::CallRawRpc {
                            request_id,
                            route,
                            name,
                            arg_hex,
                        })
                        .is_ok()
                    });
                    // No session, or one whose thread has already exited
                    // (its connection failed or closed): answer here.
                    if !sent {
                        emit_raw_rpc_error(&emitter, &answer_id, "Not connected to a device", None);
                    }
                }
                ClientCommand::TransferSpec {
                    request_id,
                    route,
                    text,
                } => {
                    let answer_id = request_id.clone();
                    let sent = session.as_ref().is_some_and(|(tx, _)| {
                        tx.send(SessionCommand::TransferSpec {
                            request_id,
                            route,
                            text,
                        })
                        .is_ok()
                    });
                    if !sent {
                        emit_raw_rpc_error(&emitter, &answer_id, "Not connected to a device", None);
                    }
                }
                ClientCommand::CheckUpgrade => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::CheckUpgrade);
                    }
                }
                ClientCommand::ResetHealthCounters => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::ResetHealthCounters);
                    }
                }
                ClientCommand::PerformUpgrade { route } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::PerformUpgrade { route });
                    }
                }
                ClientCommand::SetPublishing { enabled } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::SetPublishing(enabled));
                    }
                }
                ClientCommand::ConnectRemote { label, log_path } => {
                    stop_direct_session(&mut session);
                    playback = None;
                    let (tx, rx) = flume::unbounded();
                    let session_emitter = emitter.clone();
                    let handle = match thread::Builder::new()
                        .name("twinleaf-remote-session".into())
                        .spawn(move || run_remote_session(label, log_path, rx, session_emitter))
                    {
                        Ok(handle) => handle,
                        Err(err) => {
                            emitter.error(format!("Failed to start session thread: {err}"));
                            continue;
                        }
                    };
                    session = Some((tx, handle));
                }
                ClientCommand::RemoteIngest { data } => {
                    if let Some((tx, _)) = &session {
                        let _ = tx.send(SessionCommand::RemoteIngest(data));
                    }
                }
                ClientCommand::Shutdown => {
                    emitter.debug("direct shutdown command received");
                    stop_direct_session(&mut session);
                    emitter.status("exiting", "Rust core shutting down");
                    break;
                }
            }
        }

        stop_direct_session(&mut session);
        drop(discovery_hub);
    }

    fn stop_direct_session(session: &mut Option<(Sender<SessionCommand>, thread::JoinHandle<()>)>) {
        if let Some((tx, handle)) = session.take() {
            let _ = tx.send(SessionCommand::Stop);
            let _ = handle.join();
        }
    }

    unsafe fn send_runtime_command(runtime: *mut TwinleafRuntime, command: ClientCommand) {
        if let Some(runtime) = runtime.as_ref() {
            let _ = runtime.command_tx.send(command);
        }
    }

    unsafe fn c_string(value: *const c_char) -> Option<String> {
        if value.is_null() {
            return None;
        }
        CStr::from_ptr(value).to_str().ok().map(ToString::to_string)
    }

    /// The streams a session's sensors have, as the app lists them for
    /// `twinleaf_spec_outline`. None if the text is not such a list.
    fn known_streams(json: &str) -> Option<twinleaf_dsp::lang::Streams> {
        use twinleaf_dsp::lang::streams::{Column, Stream};

        #[derive(serde::Deserialize)]
        struct Listed {
            route: String,
            name: String,
            rate: f64,
            #[serde(default)]
            columns: Vec<ListedColumn>,
        }
        #[derive(serde::Deserialize)]
        struct ListedColumn {
            name: String,
            #[serde(default)]
            unit: String,
        }

        let listed: Vec<Listed> = serde_json::from_str(json).ok()?;
        listed
            .into_iter()
            .map(|stream| {
                // `/0/1` is two hops, and `/` is the device at the root.
                let route = stream
                    .route
                    .split('/')
                    .filter(|hop| !hop.is_empty())
                    .map(|hop| hop.parse::<u8>().ok())
                    .collect::<Option<Vec<u8>>>()?;
                Some(Stream {
                    route,
                    name: stream.name,
                    rate: stream.rate,
                    columns: stream
                        .columns
                        .into_iter()
                        .map(|column| Column {
                            name: column.name,
                            unit: column.unit,
                        })
                        .collect(),
                })
            })
            .collect()
    }

    unsafe fn json_arg(value: *const c_char) -> Option<Value> {
        let text = c_string(value)?;
        if text.is_empty() || text == "null" {
            return None;
        }
        serde_json::from_str(&text).ok()
    }

    unsafe fn ffi_rpc_arg(value: *const FfiRpcArg) -> Option<Value> {
        let value = value.as_ref()?;
        match value.tag {
            1 => Some(Value::Bool(value.bool_value != 0)),
            2 => c_string(value.string_value).map(Value::String),
            3 => serde_json::Number::from_f64(value.double_value).map(Value::Number),
            4 => Some(Value::Number(value.int_value.into())),
            5 => Some(Value::Number(value.uint_value.into())),
            _ => None,
        }
    }

    fn plot_mode_from_code(value: u8) -> PlotMode {
        match value {
            1 => PlotMode::Fft,
            _ => PlotMode::Timeseries,
        }
    }

    fn decimation_method_from_code(value: u8) -> DecimationMethod {
        match value {
            0 => DecimationMethod::None,
            _ => DecimationMethod::Fpcs,
        }
    }

    fn detrend_from_code(value: u8) -> DetrendMethod {
        match value {
            0 => DetrendMethod::None,
            1 => DetrendMethod::Mean,
            2 => DetrendMethod::Linear,
            3 => DetrendMethod::Quadratic,
            _ => DetrendMethod::Quadratic,
        }
    }

    fn export_format_from_code(value: u8) -> ExportFormat {
        match value {
            1 => ExportFormat::Hdf5,
            _ => ExportFormat::Csv,
        }
    }

    // The bridge itself, shared with the command-line binary.
    include!("main.rs");
}

#[cfg(test)]
mod app_proxy_tests {
    use super::direct::{
        twinleaf_app_proxy_outside_clients, twinleaf_runtime_create, twinleaf_runtime_destroy,
        twinleaf_string_free,
    };
    use std::ffi::CStr;
    use std::net::{SocketAddr, TcpStream};
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    /// The app's proxy is one for the process, so its tests take turns.
    static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

    extern "C" fn ignore(_kind: u32, _data: *const u8, _len: usize, _context: usize) {}

    fn answers() -> bool {
        let addr: SocketAddr = "127.0.0.1:7855".parse().unwrap();
        TcpStream::connect_timeout(&addr, Duration::from_millis(300)).is_ok()
    }

    fn wait_until(mut condition: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !condition() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        condition()
    }

    /// The outside clients' JSON, or `None` with no proxy hosted here.
    fn outside_clients() -> Option<Vec<serde_json::Value>> {
        unsafe {
            let json = twinleaf_app_proxy_outside_clients();
            if json.is_null() {
                return None;
            }
            let clients = serde_json::from_str(CStr::from_ptr(json).to_str().unwrap()).unwrap();
            twinleaf_string_free(json);
            Some(clients)
        }
    }

    #[test]
    fn the_app_proxy_runs_while_a_runtime_lives_and_stops_with_the_last() {
        let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if answers() {
            eprintln!("skipped: another proxy already serves 127.0.0.1:7855");
            return;
        }
        unsafe {
            let first = twinleaf_runtime_create(Some(ignore), 0);
            let second = twinleaf_runtime_create(Some(ignore), 0);
            assert!(!first.is_null() && !second.is_null());
            // Hosting happens on the runtime thread, so `create` returns first.
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            while !answers() && std::time::Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(
                answers(),
                "the app should host its proxy while runtimes live"
            );
            twinleaf_runtime_destroy(first);
            assert!(answers(), "a live runtime keeps the proxy running");
            twinleaf_runtime_destroy(second);
            assert!(!answers(), "the proxy stops with the last runtime");
        }
    }

    #[test]
    fn outside_clients_are_the_proxy_clients_of_other_processes() {
        let _turn = ONE_AT_A_TIME.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if answers() {
            eprintln!("skipped: another proxy already serves 127.0.0.1:7855");
            return;
        }
        assert_eq!(outside_clients(), None, "no proxy is hosted yet");
        unsafe {
            let runtime = twinleaf_runtime_create(Some(ignore), 0);
            assert!(!runtime.is_null());
            assert!(wait_until(answers), "the app should host its proxy");
            // The probes `answers` made leave the table as they close.
            assert!(wait_until(|| outside_clients() == Some(vec![])));

            // A client that never says hello, as a 1.x tool, is outside.
            let stranger = TcpStream::connect("127.0.0.1:7855").unwrap();
            assert!(wait_until(|| outside_clients().is_some_and(|c| c.len() == 1)));
            let client = &outside_clients().unwrap()[0];
            assert!(client["pid"].is_null(), "{client}");
            assert_eq!(
                client["peer"].as_str().unwrap(),
                stranger.local_addr().unwrap().to_string()
            );
            drop(stranger);
            assert!(wait_until(|| outside_clients() == Some(vec![])));

            twinleaf_runtime_destroy(runtime);
            assert_eq!(outside_clients(), None, "the proxy stopped with the runtime");
        }
    }
}

#[cfg(test)]
mod spec_outline_tests {
    use super::direct::{twinleaf_spec_outline, twinleaf_string_free};
    use std::ffi::{CStr, CString};

    /// The outline of `text` checked against `streams`, as the app asks for
    /// it.
    fn outline(text: &str, streams: Option<&str>) -> serde_json::Value {
        let text = CString::new(text).unwrap();
        let streams = streams.map(|streams| CString::new(streams).unwrap());
        unsafe {
            let json = twinleaf_spec_outline(
                text.as_ptr(),
                streams.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
            );
            assert!(!json.is_null());
            let value = serde_json::from_str(CStr::from_ptr(json).to_str().unwrap()).unwrap();
            twinleaf_string_free(json);
            value
        }
    }

    const SENSOR: &str = r#"[
        {"route": "/0", "name": "field", "rate": 1000,
         "columns": [{"name": "x", "unit": "nT"}, {"name": "y", "unit": "nT"}]},
        {"route": "/0", "name": "aux", "rate": 100,
         "columns": [{"name": "triangle", "unit": "V"}]}
    ]"#;

    #[test]
    fn a_source_names_its_stream_and_the_sensor_says_the_rest() {
        let text = "source a = aux.triangle\nsource b = field\nout y = a\nout z = b\n";
        let checked = outline(text, Some(SENSOR));
        assert_eq!(checked["ok"], true, "{checked}");
        assert_eq!(checked["problems"].as_array().unwrap().len(), 0);
        // Two sources and two outputs make a graph.
        assert!(checked["nodes"].as_array().unwrap().len() >= 2);

        // The editor's menus are filled from the same answer: each stream
        // with the source that reads it, and each function with what it
        // gives.
        let streams = checked["streams"].as_array().unwrap();
        assert_eq!(streams.len(), 2);
        assert_eq!(streams[1]["stream"], "aux");
        assert_eq!(streams[1]["signal"], "100 Hz · 1 ch · V");
        assert_eq!(streams[1]["all"]["text"], "\nsource aux = aux");
        assert_eq!(
            streams[1]["columns"][0]["one"]["text"],
            "\nsource triangle = aux.triangle"
        );
        let functions = checked["functions"].as_array().unwrap();
        let lowpass = functions
            .iter()
            .find(|function| function["name"] == "lowpass")
            .unwrap();
        assert_eq!(lowpass["usage"], "lowpass(f, order = 4, phase = causal)");
        assert_eq!(lowpass["gives"], "Butterworth low-pass");
        assert_eq!(lowpass["piped"], true);
        // A source offers outputs that begin with it.
        let source = &checked["nodes"][0];
        assert_eq!(source["kind"], "source");
        assert!(source["starts"].as_array().unwrap().len() > 3);
        assert!(source["start"].is_number());
        // With no sensor there are no streams to offer, and the functions
        // are listed all the same.
        let alone_streams = outline(text, None);
        assert_eq!(alone_streams["streams"].as_array().unwrap().len(), 0);
        assert_eq!(
            alone_streams["functions"].as_array().unwrap().len(),
            functions.len()
        );

        // With no sensor to ask, the same text has nothing to go on.
        let alone = outline(text, None);
        assert_eq!(alone["ok"], false);

        // A stream the sensor does not have is said, with what it has.
        let wrong = outline("source a = axu\nout y = a\n", Some(SENSOR));
        assert_eq!(wrong["ok"], false);
        let said = wrong["problems"].to_string();
        assert!(said.contains("there is no stream `axu` here"), "{said}");
    }

    #[test]
    fn streams_that_cannot_be_read_are_no_streams() {
        // Not a list, so there is nothing to ask, and a source that states
        // everything still checks.
        let stated = "source a = /0/field @rate(1000) @channels(x)\nout y = a\n";
        assert_eq!(outline(stated, Some("{}"))["ok"], true);
        assert_eq!(outline(stated, None)["ok"], true);
        // A device at the root has no hops.
        let root = r#"[{"route": "/", "name": "field", "rate": 10, "columns": [{"name": "x"}]}]"#;
        assert_eq!(
            outline("source a = field\nout y = a\n", Some(root))["ok"],
            true
        );
    }
}
