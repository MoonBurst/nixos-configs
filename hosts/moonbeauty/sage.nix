{ config, pkgs, lib, inputs, ... }:

let
  # ============================================================================
  # SETTINGS
  # ============================================================================
  readspeed = "+20%";

  # ONNX Runtime provider: "cpu", "rocm" or "migraphx" (AMD GPU).
  # A GPU provider falls back to CPU if it is not available.
  ortProvider = "cpu";
  ortThreads = 8;
  # "arena" = lowest RAM (~510MB worker RSS with trim), same speed as the old
  # default; "pattern" = ~745MB and slightly faster; "0" = ~1GB, fastest;
  # "1" = ~510MB, slower.
  ortLean = "arena";

  # Directory holding hubert.onnx, sage_gen.onnx, meta.json (exported once)
  onnxDir = "$HOME/.local/share/sage-tts/onnx";

  piperNative = pkgs.stdenv.mkDerivation rec {
    pname = "piper-tts-native";
    version = "2023.11.14-2";

    src = pkgs.fetchurl {
      url = "https://github.com/rhasspy/piper/releases/download/${version}/piper_linux_x86_64.tar.gz";
      sha256 = "sha256-pQy0XzVbevH211jBs2BxeHe6CjmMyMvm0qejom4iWZI=";
    };

    nativeBuildInputs = [ pkgs.autoPatchelfHook ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib pkgs.zlib ];

    installPhase = ''
      runHook preInstall
      mkdir -p $out/share/piper-native $out/bin
      cp -r . $out/share/piper-native/
      chmod +x $out/share/piper-native/piper
      ln -s $out/share/piper-native/piper $out/bin/piper
      runHook postInstall
    '';

    meta = {
      description = "Piper neural TTS — native C++ binary release (MIT, 2023.11.14-2)";
      license = lib.licenses.mit;
      platforms = [ "x86_64-linux" ];
    };
  };

  onnxruntime = pkgs.onnxruntime;

  # Native C++ voice-conversion worker (ONNX Runtime C++ API, no Python).
  rvcWorker = pkgs.stdenv.mkDerivation {
    pname = "sage-rvc-worker";
    version = "0.2.0";
    dontUnpack = true;

    buildPhase = ''
      runHook preBuild
      c++ -O2 -std=c++17 ${./sage-rvc-worker.cpp} \
        -I${onnxruntime.dev}/include/onnxruntime \
        -L${onnxruntime}/lib -lonnxruntime \
        -o sage-rvc-worker
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin
      install -m755 sage-rvc-worker $out/bin/sage-rvc-worker
      runHook postInstall
    '';

    meta = {
      description = "Sage RVC ONNX voice-conversion worker (C++, no Python)";
      license = lib.licenses.mit;
      platforms = [ "x86_64-linux" ];
    };
  };

  # ============================================================================
  # RUST DAEMON (std only, no crates)
  # ============================================================================
  daemonSrc = pkgs.writeText "sage-daemon.rs" ''
    use std::collections::BTreeSet;
    use std::env;
    use std::fs;
    use std::io::{self, BufRead, BufReader, Read, Write};
    use std::os::unix::net::UnixListener;
    use std::path::{Path, PathBuf};
    use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
    use std::thread::sleep;
    use std::time::{Duration, Instant};

    const SOCKET_PATH: &str = "/tmp/sage_tts.sock";

    // Piper's --length_scale sets speech speed natively (no ffmpeg step).
    // The factor 1.4 is calibrated against the old ffmpeg atempo pace:
    // speed 1.2x -> length_scale ~0.767, 1.4x -> 0.60, 0.8x -> 1.35.
    fn length_scale_for(speed: &str) -> String {
        let v: f64 = speed.trim().trim_end_matches('%').parse().unwrap_or(0.0);
        let s = (1.0 + v / 100.0).clamp(0.5, 2.0);
        let ls = (1.0 - 1.4 * (1.0 - 1.0 / s)).clamp(0.05, 5.0);
        format!("{:.4}", ls)
    }

    fn list_wavs(dir: &Path) -> BTreeSet<PathBuf> {
        let mut set = BTreeSet::new();
        if let Ok(rd) = fs::read_dir(dir) {
            for e in rd.flatten() {
                let p = e.path();
                if p.extension().map(|x| x == "wav").unwrap_or(false) {
                    set.insert(p);
                }
            }
        }
        set
    }

    // ---------------------------------------------------------------- Piper --

    struct Piper {
        model: String,
        length_scale: String,
        out_dir: PathBuf,
        child: Child,
        stdin: ChildStdin,
    }

    fn ensure_piper_model(model: &str) {
        if Path::new(model).exists() {
            return;
        }
        if let Some(parent) = Path::new(model).parent() {
            let _ = fs::create_dir_all(parent);
        }
        eprintln!("Downloading fast local Piper voice model...");
        let base = "https://huggingface.co/rhasspy/piper-voices/resolve/main/en/en_US/amy/medium/en_US-amy-medium.onnx";
        let _ = Command::new("curl").args(["-s", "-L", base, "-o", model]).status();
        let _ = Command::new("curl")
            .args(["-s", "-L", &format!("{}.json", base), "-o", &format!("{}.json", model)])
            .status();
    }

    fn cleanup_stale_piper_dirs() {
        if let Ok(rd) = fs::read_dir("/tmp") {
            for e in rd.flatten() {
                if e.file_name().to_string_lossy().starts_with("sage_piper_") {
                    let _ = fs::remove_dir_all(e.path());
                }
            }
        }
    }

    impl Piper {
        fn start(model: &str, length_scale: &str) -> io::Result<Piper> {
            ensure_piper_model(model);
            cleanup_stale_piper_dirs();
            let out_dir = PathBuf::from(format!("/tmp/sage_piper_{}", std::process::id()));
            fs::create_dir_all(&out_dir)?;

            let mut child = Command::new("piper")
                .args(["--model", model, "--output_dir"])
                .arg(&out_dir)
                .args(["--length_scale", length_scale])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::inherit())
                .spawn()?;
            let stdin = child.stdin.take().expect("piper stdin");
            eprintln!("Resident Piper process started (model loaded once, reused per call).");
            Ok(Piper { model: model.to_string(), length_scale: length_scale.to_string(), out_dir, child, stdin })
        }

        fn restart(&mut self) -> bool {
            let _ = self.child.kill();
            let _ = self.child.wait();
            match Piper::start(&self.model.clone(), &self.length_scale.clone()) {
                Ok(p) => {
                    *self = p;
                    true
                }
                Err(e) => {
                    eprintln!("[Piper Error] restart failed: {}", e);
                    false
                }
            }
        }

        fn send_line(&mut self, text: &str) -> io::Result<()> {
            let line = format!("{}\n", text.replace('\n', " "));
            self.stdin.write_all(line.as_bytes())?;
            self.stdin.flush()
        }

        /// Feed one line to the resident piper and wait for its wav to land.
        /// Requests are handled sequentially, so arrival order == request order.
        fn synth(&mut self, text: &str) -> Option<PathBuf> {
            if let Ok(Some(_)) = self.child.try_wait() {
                if !self.restart() {
                    return None;
                }
            }

            let before = list_wavs(&self.out_dir);

            if self.send_line(text).is_err() {
                if !self.restart() || self.send_line(text).is_err() {
                    return None;
                }
            }

            let deadline = Instant::now() + Duration::from_secs(10);
            let mut new_file: Option<PathBuf> = None;
            while Instant::now() < deadline {
                let after = list_wavs(&self.out_dir);
                if let Some(p) = after.difference(&before).next() {
                    new_file = Some(p.clone());
                    break;
                }
                sleep(Duration::from_millis(4));
            }

            let Some(file) = new_file else {
                eprintln!("[Piper Warning] timed out waiting for output wav (text: {:?})", text);
                return None;
            };

            // Piper closes the wav after the full write; one unchanged size check
            // is enough to avoid reading a half-written file.
            let mut last: i64 = -1;
            let stability_deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < stability_deadline {
                let size = fs::metadata(&file).map(|m| m.len() as i64).unwrap_or(-1);
                if size > 0 && size == last {
                    break;
                }
                last = size;
                sleep(Duration::from_millis(10));
            }
            Some(file)
        }
    }

    // ------------------------------------------------------------ RVC worker --

    struct Worker {
        child: Child,
        stdin: ChildStdin,
        stdout: BufReader<ChildStdout>,
    }

    impl Worker {
        fn start() -> io::Result<Worker> {
            let worker = env::var("SAGE_WORKER").expect("SAGE_WORKER not set");
            let mut child = Command::new(worker)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::inherit())
                .spawn()?;
            let stdin = child.stdin.take().expect("worker stdin");
            let mut stdout = BufReader::new(child.stdout.take().expect("worker stdout"));

            loop {
                let mut line = String::new();
                if stdout.read_line(&mut line)? == 0 {
                    return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "worker exited before READY"));
                }
                if line.trim() == "READY" {
                    break;
                }
            }
            Ok(Worker { child, stdin, stdout })
        }

        fn infer_once(&mut self, src: &Path, dst: &Path) -> io::Result<bool> {
            writeln!(self.stdin, "{}\t{}", src.display(), dst.display())?;
            self.stdin.flush()?;
            let mut line = String::new();
            if self.stdout.read_line(&mut line)? == 0 {
                return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "worker died"));
            }
            if !line.starts_with("OK") {
                eprintln!("[Worker] {}", line.trim());
            }
            Ok(line.starts_with("OK"))
        }

        /// Run inference; if the worker died, restart it once and retry.
        fn infer(&mut self, src: &Path, dst: &Path) -> bool {
            match self.infer_once(src, dst) {
                Ok(ok) => ok,
                Err(e) => {
                    eprintln!("[Worker] {} — restarting", e);
                    let _ = self.child.kill();
                    let _ = self.child.wait();
                    match Worker::start() {
                        Ok(w) => {
                            *self = w;
                            self.infer_once(src, dst).unwrap_or(false)
                        }
                        Err(e) => {
                            eprintln!("[Worker Error] restart failed: {}", e);
                            false
                        }
                    }
                }
            }
        }
    }

    // --------------------------------------------------------------- Pipeline --

    /// Synthesize with Piper at the target speed. No ffmpeg step: the worker
    /// resamples Piper's 22.05 kHz wav to 16 kHz itself.
    fn generate_base_speech(piper: &mut Piper, text: &str) -> Option<PathBuf> {
        let text = text.trim();
        if text.is_empty() {
            return None;
        }
        let mut clean = text.to_string();
        if !clean.ends_with(['.', '!', '?']) {
            clean.push('.');
        }

        let raw = piper.synth(&clean)?;
        if fs::metadata(&raw).map(|m| m.len() > 100).unwrap_or(false) {
            Some(raw)
        } else {
            let _ = fs::remove_file(&raw);
            None
        }
    }

    fn speak(text: &str, piper: &mut Piper, worker: &mut Worker, play: bool, n: u64) {
        let tmp = PathBuf::from(format!("/tmp/sage_req_{}_{}", std::process::id(), n));
        if fs::create_dir_all(&tmp).is_err() {
            return;
        }
        let sage = tmp.join("sage_output.wav");

        let t0 = Instant::now();
        if let Some(base) = generate_base_speech(piper, text) {
            let t1 = Instant::now();
            if worker.infer(&base, &sage) {
                let t2 = Instant::now();
                eprintln!(
                    "[INSTANT VOICE TIMING] Base Speech (piper): {:.3}s | Sage RVC: {:.3}s | Total: {:.3}s",
                    (t1 - t0).as_secs_f64(),
                    (t2 - t1).as_secs_f64(),
                    (t2 - t0).as_secs_f64()
                );
                if play && fs::metadata(&sage).map(|m| m.len() > 0).unwrap_or(false) {
                    let _ = Command::new("pw-play").arg(&sage).status();
                }
            }
            let _ = fs::remove_file(&base);
        }
        let _ = fs::remove_dir_all(&tmp);
    }

    fn main() {
        let piper_model = env::var("SAGE_PIPER_MODEL").expect("SAGE_PIPER_MODEL not set");
        let readspeed = env::var("SAGE_READSPEED").unwrap_or_else(|_| "+0%".into());
        let length_scale = length_scale_for(&readspeed);

        let _ = fs::remove_file(SOCKET_PATH);
        let listener = UnixListener::bind(SOCKET_PATH).expect("failed to bind socket");

        eprintln!("Starting Sage daemon | Speed: {} (length_scale {})", readspeed, length_scale);

        let mut piper = Piper::start(&piper_model, &length_scale).expect("failed to start piper");
        let mut worker = Worker::start().expect("failed to start RVC worker");

        eprintln!("Pre-warming pipelines...");
        speak("System ready.", &mut piper, &mut worker, false, 0);
        eprintln!("Sage Voice Model pre-loaded! Ready for notifications!");

        let mut counter: u64 = 1;
        for conn in listener.incoming() {
            let mut stream = match conn {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("[Sage Daemon Error] accept: {}", e);
                    continue;
                }
            };
            let mut buf = String::new();
            // Client sends then closes; cap input at 4 KiB like the original.
            if Read::by_ref(&mut stream).take(4096).read_to_string(&mut buf).is_err() {
                continue;
            }
            drop(stream);

            let text = buf.trim();
            if text.is_empty() {
                continue;
            }
            speak(text, &mut piper, &mut worker, true, counter);
            counter += 1;
        }
    }
  '';

  clientSrc = pkgs.writeText "sage-client.rs" ''
    use std::io::Write;
    use std::os::unix::net::UnixStream;

    fn main() {
        let text = std::env::args().skip(1).collect::<Vec<_>>().join(" ");
        match UnixStream::connect("/tmp/sage_tts.sock") {
            Ok(mut s) => {
                let _ = s.write_all(text.as_bytes());
            }
            Err(_) => {
                eprintln!("Sage daemon not running!");
                std::process::exit(1);
            }
        }
    }
  '';

  sageRs = pkgs.stdenv.mkDerivation {
    pname = "sage-tts-rs";
    version = "0.1.0";
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.rustc ];
    buildPhase = ''
      runHook preBuild
      rustc -O --edition 2021 ${daemonSrc} -o sage-daemon-rs
      rustc -O --edition 2021 ${clientSrc} -o sage-tts
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p $out/bin
      install -m755 sage-daemon-rs $out/bin/sage-daemon-rs
      install -m755 sage-tts $out/bin/sage-tts
      runHook postInstall
    '';
  };

  sage-daemon = pkgs.writeShellScriptBin "sage-daemon" ''
    export PATH="${piperNative}/bin:${pkgs.curl}/bin:${pkgs.pipewire}/bin:${pkgs.ffmpeg}/bin:$PATH"
    # Optional GPU ONNX Runtime placed in ~/.local/share/sage-tts/ort/lib
    # shadows the Nix CPU build (same SONAME).
    export LD_LIBRARY_PATH="$HOME/.local/share/sage-tts/ort/lib:${onnxruntime}/lib:${pkgs.stdenv.cc.cc.lib}/lib:${pkgs.zlib}/lib:$LD_LIBRARY_PATH"

    export SAGE_WORKER="${rvcWorker}/bin/sage-rvc-worker"
    export SAGE_ONNX_DIR="${onnxDir}"
    export SAGE_ORT_PROVIDER="${ortProvider}"
    export SAGE_ORT_THREADS="${toString ortThreads}"
    export SAGE_PIPER_MODEL="$HOME/.local/share/sage-tts/piper/en_US-amy-medium.onnx"
    export SAGE_READSPEED="${readspeed}"

    export SAGE_ORT_LEAN="${ortLean}"

    exec ${sageRs}/bin/sage-daemon-rs "$@"
  '';

  sage-client = pkgs.writeShellScriptBin "sage-tts" ''
    exec ${sageRs}/bin/sage-tts "$@"
  '';

  sage-tts-suite = pkgs.symlinkJoin {
    name = "sage-tts-suite";
    paths = [ sage-daemon sage-client ];
  };
in
{
  environment.systemPackages = [ sage-tts-suite ];

  systemd.user.services.sage-daemon = {
    description = "Sage AI Voice TTS Daemon";
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStart = "${sage-daemon}/bin/sage-daemon";
      Restart = "always";
      RestartSec = 3;
    };
  };
}
