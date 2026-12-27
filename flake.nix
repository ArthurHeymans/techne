{
  description = "Techne: a live, programmable environment and its Lisp";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Test suites run by crates/techne-vm/tests/suites.rs, pinned here.
    chibi-scheme = { url = "github:ashinn/chibi-scheme"; flake = false; };
    r7rs-benchmarks = { url = "github:ecraven/r7rs-benchmarks"; flake = false; };
    # SRFI reference implementations, loaded unchanged with their tests.
    srfi-113 = { url = "github:scheme-requests-for-implementation/srfi-113"; flake = false; };
    srfi-115 = { url = "github:scheme-requests-for-implementation/srfi-115"; flake = false; };
    srfi-128 = { url = "github:scheme-requests-for-implementation/srfi-128"; flake = false; };
    srfi-130 = { url = "github:scheme-requests-for-implementation/srfi-130"; flake = false; };
    srfi-132 = { url = "github:scheme-requests-for-implementation/srfi-132"; flake = false; };
    srfi-133 = { url = "github:scheme-requests-for-implementation/srfi-133"; flake = false; };
    srfi-151 = { url = "github:scheme-requests-for-implementation/srfi-151"; flake = false; };
  };

  outputs = { self, nixpkgs, rust-overlay, chibi-scheme, r7rs-benchmarks, srfi-113, srfi-115, srfi-128, srfi-130, srfi-132, srfi-133, srfi-151 }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs {
        inherit system;
        overlays = [ rust-overlay.overlays.default ];
      }));
      toolchainOf = pkgs: pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;
      # Libraries the editor window (crates/techne-window) loads at run time.
      windowLibsOf = pkgs: with pkgs; [ vulkan-loader libxkbcommon wayland libGL libx11 libxcursor libxi libxrandr ];
    in {
      # The `techne` binary, with Techne's Lisp, the packages it ships and
      # the manual in share/techne, where it looks for them
      # (techne_vm::library::lisp_dir; the packages are beside the Lisp).
      packages = forAll (pkgs:
        let
          toolchain = toolchainOf pkgs;
          rustPlatform = pkgs.makeRustPlatform { cargo = toolchain; rustc = toolchain; };
          techne = rustPlatform.buildRustPackage {
            pname = "techne";
            version = "0.1.0";
            src = self;
            cargoLock.lockFile = ./Cargo.lock;
            cargoBuildFlags = [ "-p" "techne-cli" ];
            # The tests need the dev shell's suites and tools: CI runs them.
            doCheck = false;
            postInstall = ''
              mkdir -p $out/share/techne/doc
              cp -r lisp $out/share/techne/lisp
              cp -r packages $out/share/techne/packages
              cp doc/manual.org $out/share/techne/doc/
              cp verify/lean/README.md $out/share/techne/doc/integer-contracts.md
            '';
            # The window opens these with dlopen.
            postFixup = ''
              patchelf --add-rpath ${pkgs.lib.makeLibraryPath (windowLibsOf pkgs)} $out/bin/techne
            '';
            meta.mainProgram = "techne";
          };
        in {
          inherit techne;
          kms-vm = import ./crates/techne-desktop/vm.nix {
            inherit nixpkgs;
            system = pkgs.stdenv.hostPlatform.system;
            windowLibs = windowLibsOf pkgs;
          };
          default = techne;
        });

      checks = forAll (pkgs: {
        shell-session = import ./shell-session.nix {
          inherit pkgs;
          techne = self.packages.${pkgs.stdenv.hostPlatform.system}.techne;
        };
      });

      devShells = forAll (pkgs:
        let
          toolchain = toolchainOf pkgs;
          llvm = "${toolchain}/lib/rustlib/${pkgs.stdenv.hostPlatform.rust.rustcTarget}/bin";
          rust = [ toolchain pkgs.cargo-nextest pkgs.cargo-llvm-cov pkgs.cargo-deny pkgs.mold ];
          windowLibs = windowLibsOf pkgs;
        in {
          # The language, tools and tests.
          default = pkgs.mkShell {
            packages = rust ++ (with pkgs; [
              libxkbcommon # the desktop crate's test binary links xkbcommon
              valgrind   # instruction counts for benchmarks (runtime/bench/icount.scm)
              python3    # generates the orgparse benchmark's input
              hyperfine  # wall-clock comparisons on a quiet machine
              chez       # reference implementation for differential tests
              typos      # spelling (_typos.toml)
              emacs-nox  # the Emacs client's tests (editors/emacs/techne-test.el)
              ripgrep    # remote project search (lisp/editor/project-remote-search.scm)
              jujutsu    # version control tests (packages/vc)
              bashInteractive fish zsh starship zoxide # M-x shell startup profiles
            ]);
            TECHNE_R7RS_TESTS = "${chibi-scheme}/tests/r7rs-tests.scm";
            TECHNE_R7RS_BENCHMARKS = "${r7rs-benchmarks}";
            # One directory per SRFI reference implementation (srfi-128, ...).
            TECHNE_SRFI_SOURCES = pkgs.linkFarm "srfi-sources" [
              { name = "srfi-113"; path = srfi-113; }
              { name = "srfi-115"; path = srfi-115; }
              { name = "srfi-128"; path = srfi-128; }
              { name = "srfi-130"; path = srfi-130; }
              { name = "srfi-132"; path = srfi-132; }
              { name = "srfi-133"; path = srfi-133; }
              { name = "srfi-151"; path = srfi-151; }
            ];
            # cargo-llvm-cov needs the LLVM that rustc was built with.
            LLVM_COV = "${llvm}/llvm-cov";
            LLVM_PROFDATA = "${llvm}/llvm-profdata";
          };

          # Everything above plus what running the editor window needs, and a
          # headless Wayland session to run it in (crates/techne-window/headless.scm).
          window = pkgs.mkShell {
            packages = rust ++ (with pkgs; [ sway grim wtype foot libxkbcommon pkg-config wayland-utils wl-clipboard
              libinput libgbm libdrm seatd systemd ]);
            TECHNE_GTK_DEMO = "${pkgs.gtk4.dev}/bin/gtk4-demo";
            TECHNE_SOFTWARE_EGL_DRIVER = "${pkgs.mesa}/share/glvnd/egl_vendor.d/50_mesa.json";
            LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath windowLibs;
            # Opt in for CI or machines without a GPU; never override the
            # desktop's driver when running an ordinary editor window.
            TECHNE_SOFTWARE_VULKAN_DRIVER = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";
            # Fonts for the headless session's commands, which headless.scm
            # gives them: a machine may have no monospace font of its own.
            # These alone, so that what a screenshot shows does not depend
            # on the machine's own font configuration.
            TECHNE_HEADLESS_FONTCONFIG = pkgs.writeText "techne-headless-fonts.conf" ''
              <?xml version="1.0"?>
              <!DOCTYPE fontconfig SYSTEM "fonts.dtd">
              <fontconfig>
                <dir>${pkgs.dejavu_fonts}/share/fonts</dir>
              </fontconfig>
            '';
          };

          # Only the opt-in Scheme contract tests need Lean.
          lean = pkgs.mkShell {
            packages = [ pkgs.lean4 ];
            TECHNE_LEAN = "${pkgs.lean4}/bin/lean";
          };

          # Verus (unbounded deductive verification) on its own
          # pinned Rust 1.100.1 toolchain, keeping `default` on rust-toolchain.toml.
          verus = let
            verusVersion = "0.2026.12.13.c2ee748";
            verusRust = pkgs.rust-bin.stable."1.100.1".minimal.override {
              extensions = [ "rustc-dev" ];
            };
            verusSrc = {
              x86_64-linux = pkgs.fetchzip {
                url = "https://github.com/verus-lang/verus/releases/download/release/${verusVersion}/verus-${verusVersion}-x86-linux.zip";
                hash = "sha256-omtfw/x1kzRUwiTkFeX+03YXXDQ90w8cmpnWN8cvfmM=";
              };
              aarch64-linux = pkgs.fetchzip {
                url = "https://github.com/verus-lang/verus/releases/download/release/${verusVersion}/verus-${verusVersion}-arm64-linux.zip";
                hash = "sha256-W/a+9zPOXwUjsjdQVvfrZqvQsf+34m5Xfinj/FLQ3Pg=";
              };
            }.${pkgs.stdenv.hostPlatform.system};
            verusPkg = pkgs.stdenvNoCC.mkDerivation {
              pname = "verus";
              version = verusVersion;
              src = verusSrc;
              nativeBuildInputs = [ pkgs.autoPatchelfHook ];
              buildInputs = [ pkgs.stdenv.cc.cc.lib verusRust ];
              # rust_verify links librustc_driver from verusRust/lib.
              autoPatchelfIgnoreMissingDeps = [ "librustc_driver-*.so" ];
              dontStrip = true;
              installPhase = ''
                mkdir -p $out/libexec/verus $out/bin
                cp -r . $out/libexec/verus/
                chmod +x $out/libexec/verus/{verus,rust_verify,cargo-verus,z3}
                ln -s $out/libexec/verus/verus $out/bin/verus
                ln -s $out/libexec/verus/cargo-verus $out/bin/cargo-verus
              '';
              postFixup = ''
                patchelf --add-rpath ${verusRust}/lib $out/libexec/verus/rust_verify
              '';
            };
          in pkgs.mkShell {
            packages = [ verusPkg verusRust ];
            VERUS_Z3_PATH = "${verusPkg}/libexec/verus/z3";
            # Use Nix's pinned verusRust even when rustup is on PATH (e.g. CI).
            VERUS_USE_RUSTUP = "0";
          };

        });
    };
}
