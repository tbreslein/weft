{
  description = "Tyxt — an Emacs-inspired code editor for agentic engineering";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ];

      version = "0.0.20";
      sourceHash = "sha256-RkPexNHGgn8bID0+2mP7otw2nbxBY3uH7w0r8uy3XQQ=";

      sources = {
        aarch64-darwin = {
          file = "blood-${version}-macos-arm64.tar.gz";
          hash = "sha256-N9yIOi13pTMVJjMdo6/BDteW66rnOcXWduBWFPPNTZI=";
        };
        x86_64-linux = {
          file = "blood-${version}-linux-x86_64.tar.gz";
          hash = "sha256-hMVuuvkEPev7NG7LHhRjv+WPla1TOITysmuJDX19kcc=";
        };
        aarch64-linux = {
          file = "blood-${version}-linux-arm64.tar.gz";
          hash = "sha256-CnQ6dSvJV3u4jztKc8oVkCX1OX2JN1TIaK2uwXmbKAw=";
        };
      };

      mkBlood =
        system: pkgs:
        let
          src = sources.${system};
          lib = pkgs.lib;
          isLinux = pkgs.stdenv.hostPlatform.isLinux;
          bloodSource = pkgs.fetchFromGitHub {
            owner = "anomalyco";
            repo = "blood";
            rev = "v${version}";
            hash = sourceHash;
          };
        in
        pkgs.stdenvNoCC.mkDerivation {
          pname = "blood";
          inherit version;

          src = pkgs.fetchurl {
            url = "https://github.com/anomalyco/blood/releases/download/v${version}/${src.file}";
            hash = src.hash;
          };

          sourceRoot = ".";
          dontConfigure = true;
          dontStrip = true;
          dontFixup = true;

          nativeBuildInputs = [ pkgs.makeWrapper ]
            ++ lib.optionals isLinux [
              pkgs.clang
              pkgs.lld
              pkgs.patchelf
            ];
          buildInputs = lib.optionals isLinux [
            pkgs.glibc
            pkgs.glibc.dev
          ];

          # The release archive's std-store is sealed against the exact binary.
          # On Linux patching the ELF invalidates that seal, so patch before
          # sealing and rebuild std-store from the matching Blood source.
          buildPhase = if isLinux then ''
            runHook preBuild

            work=$TMPDIR/tyxt-blood-build
            mkdir -p "$work/src" "$work/home"
            cp -R ${bloodSource}/. "$work/src/"
            chmod -R u+w "$work/src"

            patchelf --set-interpreter ${pkgs.stdenv.cc.bintools.dynamicLinker} \
              --set-rpath ${pkgs.glibc}/lib ./blood

            blood_bin=$PWD/blood
            (
              cd "$work/src"
              export HOME="$work/home"
              export BLOOD_STD_STORE=0
              export BLOOD_OBJ_CACHE=0
              export BLOOD_CC=${pkgs.clang}/bin/clang
              export BLOOD_LD=${pkgs.lld}/bin/lld
              export PATH=${pkgs.clang}/bin:${pkgs.lld}/bin:$PATH
              "$blood_bin" build --std-store "$work/std-store"
            )

            rm -rf ./std-store
            mv "$work/std-store" ./std-store
            rm -rf "$work"

            runHook postBuild
          '' else ":";

          installPhase = ''
            runHook preInstall

            mkdir -p $out/libexec/blood $out/bin
            cp -R . $out/libexec/blood
            chmod +x $out/libexec/blood/blood
            makeWrapper $out/libexec/blood/blood $out/bin/blood

            if [ -x $out/libexec/blood/blood-dev ]; then
              makeWrapper $out/libexec/blood/blood-dev $out/bin/blood-dev
            fi

            runHook postInstall
          '';

          meta = {
            description = "Blood compiler toolchain";
            homepage = "https://blood-lang.org";
            license = lib.licenses.mit;
            sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
            platforms = systems;
          };
        };

      eachSystem =
        f: nixpkgs.lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
    in
    {
      packages = eachSystem (
        system: pkgs:
        let
          blood = mkBlood system pkgs;
        in
        {
          inherit blood;
          default = blood;
        }
      );

      devShells = eachSystem (
        system: pkgs:
        {
          default = pkgs.mkShell {
            packages = [
              (mkBlood system pkgs)
              pkgs.git
              pkgs.curl
              pkgs.cacert
            ]
            ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
              pkgs.clang
              pkgs.lld
            ];

            env = {
              SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
              BLOOD_CC = "${pkgs.clang}/bin/clang";
              BLOOD_LD = "${pkgs.lld}/bin/lld";
            };

            shellHook = ''
              echo "Tyxt dev shell — $(blood --version | head -n 1)"
            '';
          };
        }
      );
    };
}
