{
  description = "The unpin readme renderer — renders the README an unpins program carries inside itself (the `unpin readme` verb)";

  nixConfig = {
    extra-substituters = [ "https://unpins.cachix.org" ];
    extra-trusted-public-keys = [ "unpins.cachix.org-1:DDaShjbZ8VvcqxeTcAU3kV9vxZQBlyb7V/uLBHfTynI=" ];
  };

  # Rust cross-compiles to every target natively — Windows goes through mingw
  # (a real `.exe`), not Cosmopolitan. So unlike the C-based `unpin-man`, this
  # helper needs no cosmo path: it is just another Rust crate built exactly the
  # way `unpin` itself is. This flake mirrors unpins/unpin's flake.nix.
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-25.11";
    unpins-lib.url = "github:unpins/nix-lib";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, unpins-lib, rust-overlay }:
    let
      ulib = unpins-lib.lib;
      nixpkgsFor = ulib.forAllNative (system: import nixpkgs {
        inherit system;
        overlays = [ rust-overlay.overlays.default ];
      });

      version = (nixpkgs.lib.importTOML ./Cargo.toml).package.version;

      src = nixpkgs.lib.cleanSourceWith {
        src = ./.;
        # The src is the whole tree, so anything the cargo build never reads has to
        # be filtered out or a docs-only (or flake-only) commit re-hashes the
        # binary on every target. .github was already here for that reason.
        filter = path: _:
          let base = baseNameOf (toString path); in
          !(base == "target" || nixpkgs.lib.hasPrefix "result" base
            || base == ".github" || base == "CHANGELOG.md"
            || base == "flake.nix" || base == "flake.lock");
      };

      mkPkg = { rustPlatform, env ? {}, auditable ? true }:
        (rustPlatform.buildRustPackage {
          pname = "unpin-readme";
          inherit version src auditable env;
          cargoLock.lockFile = ./Cargo.lock;
          doCheck = false;
        }).overrideAttrs (_: { stripAllList = [ "bin" ]; });

      # withDnsFallback links the __wrap_getaddrinfo archive into the
      # linux-static binary so it resolves names where /etc/resolv.conf is
      # absent (Android, minimal containers) — unpin-readme fetches over the
      # network, so it needs the same fix unpin and the C catalog get. Rust's
      # std::net resolution emits the libc getaddrinfo symbol, caught by the
      # `--wrap` at the final cc-driven link. No-op on darwin/windows; the cross
      # targets get it too via mkCross (unsalted NIX_LDFLAGS → cross host
      # cc-wrapper). See unpins/nix-lib withDnsFallback.
      nativePkg = system:
        ulib.withDnsFallback nixpkgsFor.${system}.pkgsStatic (mkPkg {
          rustPlatform = nixpkgsFor.${system}.pkgsStatic.rustPlatform;
          env.RUSTFLAGS = "-C relocation-model=static";
        });

      # auditable=false: rustc + LTO + cargo-auditable overflows mingw's 32-bit
      # relocation limit. Plain `cargo build --target` skips auditable.
      # withDnsFallback now links the fallback on windows too (--wrap + the
      # COFF-compiled archive), so unpin-readme's repo-fetch resolves names when
      # the OS resolver can't be reached.
      windowsPkg = ulib.withDnsFallback nixpkgsFor.x86_64-linux.pkgsCross.mingwW64 (mkPkg {
        rustPlatform = nixpkgsFor.x86_64-linux.pkgsCross.mingwW64.rustPlatform;
        auditable = false;
      });

      # rustc injects `-liconv` on darwin; the default cross stdenv ships
      # libiconv as a dylib, which action-build rejects. pkgsStatic.libiconv
      # first on buildInputs makes the linker pick the `.a` and emit no dylib
      # load command. Only libiconv goes static — the rest of the cross stays
      # non-static so the broken cctools/xar-static cascade isn't pulled in.
      # withDnsFallback on the non-static `cross` scope (darwin needs only a .a
      # for ld64 -force_load, sidestepping the broken cross-darwin pkgsStatic).
      darwinX86Pkg =
        let cross = nixpkgsFor.aarch64-darwin.pkgsCross.x86_64-darwin; in
        ulib.withDnsFallback cross
        ((mkPkg { rustPlatform = cross.rustPlatform; }).overrideAttrs (old: {
          buildInputs = [ cross.pkgsStatic.libiconv ] ++ (old.buildInputs or [ ]);
          # buildInputs above only covers the target (x86_64) link. But in this
          # arm→x86 cross the proc-macros are compiled for the BUILD host
          # (aarch64) and rustc links each one as a `.dylib` with `-liconv` —
          # and the build→build cc-wrapper has no libiconv in its search path,
          # so that link fails. (unpin only escapes this because its proc-macro
          # dylibs come pre-built from cachix; a cold/new crate links them and
          # breaks.) `depsBuildBuild` did NOT populate the flag, so push the
          # `-L` straight onto the var the build→build wrapper actually reads:
          # `NIX_LDFLAGS_<suffixSalt>`, salt = arm64_apple_darwin (confirmed via
          # `cross.buildPackages.stdenv.cc.suffixSalt`), with the build-arch
          # (aarch64) libiconv — not the x86_64 target one.
          NIX_LDFLAGS_arm64_apple_darwin = "-L${cross.buildPackages.libiconv}/lib";
        }));

      # Shared rustup-distributed toolchain: rustc as a native binary plus a
      # precompiled `rust-std-<triple>` per cross target — no source build of
      # cross-rustc. Fetched once across the musl crosses below.
      rustToolchain = pkgs: pkgs.rust-bin.stable.latest.default.override {
        targets = [
          "i686-unknown-linux-musl"
          "armv7-unknown-linux-musleabihf"
          "powerpc64le-unknown-linux-musl"
          "riscv64gc-unknown-linux-musl"
        ];
      };

      # Cross build for musl targets: rust-overlay rustc + rustup `rust-std` +
      # the cross C toolchain in `crossPkgs.stdenv` (for ring's C+asm and the
      # final link). `crossPkgs.makeRustPlatform` bakes `--target <triple>` and
      # `CC_<TARGET>`/`CARGO_TARGET_<TARGET>_LINKER` into the build hook.
      mkCross = crossPkgs:
        let rust = rustToolchain crossPkgs.buildPackages; in
        ulib.withDnsFallback crossPkgs.pkgsStatic (mkPkg {
          rustPlatform = crossPkgs.makeRustPlatform { cargo = rust; rustc = rust; };
          auditable = false;
          # rust-overlay's musl specs default to crt-static=false (rustup's
          # convention); the explicit `+crt-static` keeps the binary from
          # carrying a musl dynamic-link interpreter that action-build rejects.
          env.RUSTFLAGS = "-C target-feature=+crt-static";
        });

      linuxI686Pkg    = mkCross nixpkgsFor.x86_64-linux.pkgsCross.musl32;
      linuxPpc64lePkg = mkCross nixpkgsFor.x86_64-linux.pkgsCross.musl-power;

      # riscv64-musl isn't pre-cooked in pkgsCross — spell the triple out.
      linuxRiscv64Pkg = mkCross (import nixpkgs {
        system = "x86_64-linux";
        overlays = [ rust-overlay.overlays.default ];
        crossSystem = { config = "riscv64-unknown-linux-musl"; };
      });

      # Built on the ubuntu-24.04-arm runner, so this lives under aarch64-linux.
      linuxArmv7lPkg = mkCross nixpkgsFor.aarch64-linux.pkgsCross.muslpi;

      nativePackages = ulib.forAllNative (system: { default = nativePkg system; });
    in
    {
      packages = nativePackages // {
        x86_64-linux = nativePackages.x86_64-linux // {
          "windows-x86_64" = windowsPkg;
          "linux-i686" = linuxI686Pkg;
          "linux-ppc64le" = linuxPpc64lePkg;
          "linux-riscv64" = linuxRiscv64Pkg;
        };
        aarch64-linux = nativePackages.aarch64-linux // {
          "linux-armv7l" = linuxArmv7lPkg;
        };
        aarch64-darwin = nativePackages.aarch64-darwin // {
          "darwin-x86_64" = darwinX86Pkg;
        };
      };

      apps = ulib.forAllNative (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/unpin-readme";
        };
      });

      # CI manifest read by unpins/action-build (`nix eval .#manifest`), same
      # hand-rolled shape as unpins/unpin: no mkStandaloneFlake here, and
      # `smoke` has no workflow input, so this attr is the only way to opt in.
      # Without it action-build skips the smoke on every runner AND skips the
      # whole smoke_windows job, leaving the .exe never executed anywhere.
      # package_name still comes from the workflow's `with:`.
      manifest = {
        smoke = [ "--version" ];
        smoke_pattern = "^unpin-readme [0-9]+\\.[0-9]+";
      };
    };
}
