use std::io::Write;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use firefight_agent::config::{self, AgentConfig};
use firefight_agent::display::{self, Display};
use firefight_agent::exec::{Runner, SOUND_STARTED};
use firefight_agent::session;
use firefight_agent::sound::SoundPlayer;
use firefight_core::DEFAULT_AGENT_UI_PORT;
use tokio::net::TcpListener;

const USAGE: &str = "usage: firefight-agent [--server <host:port|https://host>] [--name <name>] [--ui-port <port>] \
[--config <path>] [--enroll-key-file <path>] [--display <firefight app> [--display-arg <arg>]...] \
[--system [--login-command <cmd>]]";

#[tokio::main]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1).peekable();
    if args.peek().map(String::as_str) == Some("play-sound") {
        // No logging: stdout tells the agent when the sound started, stderr why it didn't.
        if let Err(e) = play_sound(args.skip(1).collect()).await {
            eprintln!("{e:#}");
            std::process::exit(1);
        }
        return Ok(());
    }

    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()))
        .init();

    let (mut server, mut name, mut ui_port) = (None, None, None);
    let mut config_path = None;
    let mut enroll_key_file: Option<PathBuf> = None;
    // The client display to keep running alongside the agent, if any.
    let mut display: Option<PathBuf> = None;
    let mut display_args = vec![];
    let mut system = false;
    let mut login_command: Option<String> = None;
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--server" => server = Some(args.next().context(USAGE)?),
            "--name" => name = Some(args.next().context(USAGE)?),
            "--ui-port" => ui_port = Some(args.next().context(USAGE)?.parse().context("invalid --ui-port")?),
            "--config" => config_path = Some(PathBuf::from(args.next().context(USAGE)?)),
            "--enroll-key-file" => enroll_key_file = Some(PathBuf::from(args.next().context(USAGE)?)),
            "--display" => display = Some(PathBuf::from(args.next().context(USAGE)?)),
            "--display-arg" => display_args.push(args.next().context(USAGE)?),
            "--system" => system = true,
            "--login-command" => login_command = Some(args.next().context(USAGE)?),
            "-h" | "--help" => {
                println!("{USAGE}");
                return Ok(());
            }
            other => bail!("unknown argument {other}\n{USAGE}"),
        }
    }
    if display.is_none() && !display_args.is_empty() {
        bail!("--display-arg needs --display\n{USAGE}");
    }
    if login_command.is_some() && !system {
        bail!("--login-command needs --system\n{USAGE}");
    }
    let config_path = config_path.unwrap_or_else(|| match system {
        true => config::system_config_path(),
        false => config::default_config_path(),
    });

    // Command-line values override the config file; the result is saved back.
    let mut cfg = match AgentConfig::load(&config_path)? {
        Some(c) => c,
        None => AgentConfig {
            server: server.clone().context(format!("--server is required on first run\n{USAGE}"))?,
            name: config::hostname(),
            ui_port: DEFAULT_AGENT_UI_PORT,
            host_id: None,
            token: None,
            enroll_key: None,
        },
    };
    if let Some(s) = server {
        if s != cfg.server {
            // Credentials belong to a specific server.
            cfg.host_id = None;
            cfg.token = None;
        }
        cfg.server = s;
    }
    if let Some(n) = name {
        cfg.name = n;
    }
    if let Some(p) = ui_port {
        cfg.ui_port = p;
    }
    cfg.save(&config_path)?;
    if let Some(path) = enroll_key_file {
        let key = std::fs::read_to_string(&path).with_context(|| format!("reading {}", path.display()))?;
        cfg.enroll_key = Some(key.trim().to_string()).filter(|k| !k.is_empty());
    }

    let ui_addr = format!("127.0.0.1:{}", cfg.ui_port);
    let ui = TcpListener::bind(&ui_addr).await.with_context(|| format!("binding {ui_addr}"))?;
    tracing::info!("client display socket on ws://{ui_addr}, config in {}", config_path.display());
    if !system {
        if let Some(program) = display {
            display::supervise(Display { program, args: display_args }, cfg.ui_port);
        }
        return firefight_agent::run(cfg, Some(config_path), ui).await;
    }

    tracing::info!("running as a system service, following the desktop session on the screen");
    let sessions = session::watch();
    if let Some(program) = display {
        display::supervise_sessions(Display { program, args: display_args }, cfg.ui_port, sessions.clone());
    }
    let runner = Runner::System { sessions, login_command: login_command.map(Into::into) };
    // Return on SIGTERM/SIGINT rather than die, so the runtime shuts down and drops what is still
    // running in the user's session (the display, commands, sounds), which kills it.
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    tokio::select! {
        r = firefight_agent::run_with(cfg, Some(config_path), ui, runner) => r,
        _ = term.recv() => Ok(()),
        _ = tokio::signal::ctrl_c() => Ok(()),
    }
}

/// `firefight-agent play-sound <sound> <volume> [<seconds>]`: plays one sound and exits. A system
/// agent runs this in the user's session to reach their audio server. Prints a line once playing.
async fn play_sound(args: Vec<String>) -> Result<()> {
    let [sound, volume, rest @ ..] = args.as_slice() else {
        bail!("usage: firefight-agent play-sound <sound> <volume> [<seconds>]")
    };
    let volume: f32 = volume.parse().context("invalid volume")?;
    let duration = match rest {
        [] => None,
        [secs] => Some(Duration::from_secs(secs.parse().context("invalid seconds")?)),
        _ => bail!("too many arguments"),
    };
    // Held until the sound ends: dropping the player stops its thread, and the sound with it.
    let player = SoundPlayer::spawn();
    let done = player.play(None, sound.clone(), volume, duration).await.map_err(anyhow::Error::msg)?;
    let mut out = std::io::stdout();
    writeln!(out, "{SOUND_STARTED}")?;
    out.flush()?;
    let _ = done.await;
    Ok(())
}
