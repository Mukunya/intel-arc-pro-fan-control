{ stdenv
, lib
, makeWrapper
, bash
, coreutils
, findutils
, gawk
, gnugrep
, gnused
, util-linux
, python3
, gtk4
, libadwaita
, graphene
, gobject-introspection
, cairo
, glib
, pango
, harfbuzz
}:

let
  pythonEnv = python3.withPackages (ps: [ ps.pygobject3 ps.pycairo ]);
  runtimePath = lib.makeBinPath [
    bash
    coreutils
    findutils
    gawk
    gnugrep
    gnused
    util-linux
  ];
  giTypeLibPath = lib.makeSearchPath "lib/girepository-1.0" [
    gtk4
    libadwaita
    graphene
    gobject-introspection
    glib.out
    pango.out
    harfbuzz
  ];
  libraryPath = lib.makeLibraryPath [ gtk4 libadwaita graphene cairo ];
in
stdenv.mkDerivation {
  pname = "intel-arc-pro-fan-control";
  version = "1.0.0";
  src = ../.;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin" "$out/libexec" "$out/share/applications"

    for tool in \
      xe-fan-curve xe-gpu-tune xe-gpu-temps xe-gpu xe-gpu-oc \
      xe-gpu-stress xe-gpu-vramd
    do
      install -m755 "$src/scripts/$tool.sh" "$out/libexec/$tool"
      makeWrapper ${bash}/bin/bash "$out/bin/$tool" \
        --add-flags "$out/libexec/$tool" \
        --prefix PATH : "$out/bin:${runtimePath}"
    done

    install -m755 "$src/gui/xe-gpu-gui.py" "$out/libexec/xe-gpu-gui.py"
    substituteInPlace "$out/libexec/xe-gpu-gui.py" \
      --replace-fail /usr/local/bin/xe-fan-curve "$out/bin/xe-fan-curve" \
      --replace-fail /usr/local/bin/xe-gpu-tune "$out/bin/xe-gpu-tune" \
      --replace-fail /usr/local/bin/xe-gpu-oc "$out/bin/xe-gpu-oc" \
      --replace-fail /usr/local/bin/xe-gpu-stress "$out/bin/xe-gpu-stress"

    makeWrapper ${pythonEnv}/bin/python "$out/bin/xe-gpu-gui" \
      --add-flags "$out/libexec/xe-gpu-gui.py" \
      --prefix PATH : "$out/bin:${runtimePath}" \
      --prefix GI_TYPELIB_PATH : "${giTypeLibPath}" \
      --prefix LD_LIBRARY_PATH : "${libraryPath}"

    substitute "$src/gui/xe-gpu-gui.desktop" "$out/share/applications/xe-gpu-gui.desktop" \
      --replace-fail "Exec=xe-gpu-gui" "Exec=$out/bin/xe-gpu-gui"

    install -Dm644 "$src/LICENSE" "$out/share/licenses/$pname/LICENSE"

    runHook postInstall
  '';

  meta = {
    description = "Intel Arc Pro fan control, monitoring, and GPU tuning tools";
    homepage = "https://github.com/exzile/intel-arc-pro-fan-control";
    license = lib.licenses.mit;
    platforms = [ "x86_64-linux" ];
    mainProgram = "xe-gpu";
  };
}
