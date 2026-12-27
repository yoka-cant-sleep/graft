{
  description = "graft — Zero-bloat Linux-native Mod Manager (Zig CLI & TUI)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      appimageRuntime = pkgs.fetchurl {
        url = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64";
        hash = "sha256-L8qLRDySUQ8Ug6iD9gBhrQm0a5eLJjHIB82HOkfsJg0=";
      };

      mkGraft = { target ? null }:
        pkgs.stdenvNoCC.mkDerivation {
          pname = "graft";
          version = "0.2.0";
          src = self;

          nativeBuildInputs = [ pkgs.zig ];

          dontConfigure = true;
          dontFixup = target != null;

          buildPhase = ''
            runHook preBuild
            export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
            export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
            zig build \
              ${if target != null then "-Dtarget=${target}" else ""} \
              -Doptimize=ReleaseSafe \
              --prefix "$out"
            runHook postBuild
          '';

          installPhase = ''
            runHook preInstall
            # Installed directly into $out by zig build --prefix
            runHook postInstall
          '';

          meta = with pkgs.lib; {
            description = "Zero-bloat Linux-native Mod Manager (TUI & CLI) written in Zig";
            license = licenses.mit;
            platforms = [ "x86_64-linux" ];
            mainProgram = "graft";
          };
        };

      graftNative = mkGraft { };
      graftStatic = mkGraft { target = "x86_64-linux-musl"; };

      graftAppDir = pkgs.runCommand "graft-appdir" { } ''
        mkdir -p "$out/usr/bin"
        cp "${graftStatic}/bin/graft" "$out/usr/bin/graft"
        cp "${self}/packaging/graft.desktop" "$out/graft.desktop"
        cp "${self}/packaging/graft.svg" "$out/graft.svg"
        ln -s graft.svg "$out/.DirIcon"
        cat > "$out/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/bin/graft" "$@"
EOF
        chmod +x "$out/AppRun" "$out/usr/bin/graft"
      '';

      graftAppImage = pkgs.runCommand "graft-0.1.0-x86_64.AppImage"
        {
          nativeBuildInputs = [ pkgs.squashfsTools ];
        }
        ''
          mkdir -p "$out"
          mksquashfs "${graftAppDir}" "$TMPDIR/graft.squashfs" \
            -root-owned -noappend -comp gzip -no-xattrs -quiet
          cat "${appimageRuntime}" "$TMPDIR/graft.squashfs" > "$out/graft-x86_64.AppImage"
          chmod +x "$out/graft-x86_64.AppImage"
        '';
    in
    {
      packages.${system} = {
        default = graftNative;
        static = graftStatic;
        appdir = graftAppDir;
        appimage = graftAppImage;
      };

      apps.${system}.default = {
        type = "app";
        program = "${graftNative}/bin/graft";
      };

      devShells.${system}.default = pkgs.mkShell {
        packages = [
          pkgs.zig
          pkgs.squashfsTools
        ];
      };
    };
}
