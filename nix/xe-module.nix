{
  lib,
  stdenv,
  python3,
  kernel,
  kernelModuleMakeFlags,
}:

stdenv.mkDerivation {
  pname = "xe-arc-pro";
  version = kernel.modDirVersion;

  src = kernel.src;

  nativeBuildInputs = kernel.moduleBuildDependencies ++ [ python3 ];
  buildInputs = [ kernel ];

  patches = [ ../patch/xe-fan-control-168027-cachyos-7.1.2.patch ];
  patchFlags = [ "-p1" "--fuzz=5" ];

  postPatch = ''
    xeDir=drivers/gpu/drm/xe
    install -m644 ${../kernel/xe_gt_oc.c} "$xeDir/xe_gt_oc.c"
    install -m644 ${../kernel/xe_gt_oc.h} "$xeDir/xe_gt_oc.h"

    ${python3}/bin/python3 - "$xeDir" <<'PY'
    import pathlib
    import re
    import sys

    xe = pathlib.Path(sys.argv[1])

    makefile = xe / "Makefile"
    lines = makefile.read_text().splitlines()
    if not any("xe_gt_oc.o" in line for line in lines):
        for index, line in enumerate(lines):
            if "xe_gt_freq.o" in line:
                indent = line[:len(line) - len(line.lstrip())]
                lines.insert(index + 1, indent + "xe_gt_oc.o \\")
                break
        else:
            raise SystemExit("xe module Makefile has no xe_gt_freq.o anchor")
        makefile.write_text("\n".join(lines) + "\n")

    gt = xe / "xe_gt.c"
    source = gt.read_text()
    include = '#include "xe_gt_freq.h"\n'
    if '#include "xe_gt_oc.h"' not in source:
        if include not in source:
            raise SystemExit("xe_gt.c has no xe_gt_freq.h include anchor")
        source = source.replace(include, include + '#include "xe_gt_oc.h"\n', 1)

    init = "\terr = xe_gt_freq_init(gt);\n\tif (err)\n\t\treturn err;\n"
    if "xe_gt_oc_init(gt)" not in source:
        if init not in source:
            raise SystemExit("xe_gt.c has no xe_gt_freq_init() anchor")
        source = source.replace(
            init,
            init + "\n\terr = xe_gt_oc_init(gt);\n\tif (err)\n\t\treturn err;\n",
            1,
        )
    gt.write_text(source)

    gt_debugfs = xe / "xe_gt_debugfs.c"
    source = gt_debugfs.read_text()
    include = '#include "xe_gt.h"\n'
    if '#include "xe_gt_oc.h"' not in source:
        if include not in source:
            raise SystemExit("xe_gt_debugfs.c has no xe_gt.h include anchor")
        source = source.replace(include, include + '#include "xe_gt_oc.h"\n', 1)

    debugfs_root = "\troot->d_inode->i_private = gt;\n"
    if "xe_gt_oc_debugfs_register(gt, root);" not in source:
        if debugfs_root not in source:
            raise SystemExit("xe_gt_debugfs.c has no debugfs root anchor")
        source = source.replace(
            debugfs_root,
            debugfs_root + "\n\txe_gt_oc_debugfs_register(gt, root);\n",
            1,
        )
    gt_debugfs.write_text(source)

    hwmon = xe / "xe_hwmon.c"
    source = hwmon.read_text()

    def function_body(text, name):
        match = re.search(r"static int\n" + re.escape(name) + r"\(", text)
        if not match:
            raise SystemExit(f"xe_hwmon.c has no {name}() callback")
        end = text.find("\n}\n", match.start())
        if end < 0:
            raise SystemExit(f"could not find end of {name}() callback")
        return match.start(), end + 3

    def add_pwm_case(text, name, helper, anchor):
        start, end = function_body(text, name)
        callback = text[start:end]
        case = (
            "\tcase hwmon_pwm:\n"
            f"\t\treturn {helper}(hwmon, attr, channel, val);\n"
        )

        if "\tcase hwmon_pwm:" not in callback and case in text:
            text = text.replace(case, "", 1)
            start, end = function_body(text, name)
            callback = text[start:end]

        if "\tcase hwmon_pwm:" not in callback:
            anchors = [
                (
                    "\tcase hwmon_curr:\n"
                    f"\t\tret = {anchor}(hwmon, attr, channel, val);\n"
                    "\t\tbreak;\n",
                    "\tcase hwmon_pwm:\n"
                    f"\t\tret = {helper}(hwmon, attr, channel, val);\n"
                    "\t\tbreak;\n",
                ),
                (
                    "\tcase hwmon_curr:\n"
                    f"\t\treturn {anchor}(hwmon, attr, channel, val);\n",
                    "\tcase hwmon_pwm:\n"
                    f"\t\treturn {helper}(hwmon, attr, channel, val);\n",
                ),
            ]
            for existing, addition in anchors:
                if existing in callback:
                    callback = callback.replace(existing, existing + addition, 1)
                    break
            else:
                raise SystemExit(f"xe_hwmon {name}() has no {anchor}() anchor")

        if (
            "\tint ret;" in callback
            and "xe_pm_runtime_put(hwmon->xe);" in callback
            and case in callback
        ):
            callback = callback.replace(
                case,
                "\tcase hwmon_pwm:\n"
                f"\t\tret = {helper}(hwmon, attr, channel, val);\n"
                "\t\tbreak;\n",
                1,
            )

        if "\tcase hwmon_pwm:" not in callback or "xe_hwmon_pwm_" not in callback:
            raise SystemExit(f"could not normalize the {name}() PWM case")

        return text[:start] + callback + text[end:]

    source = add_pwm_case(source, "xe_hwmon_read", "xe_hwmon_pwm_read", "xe_hwmon_curr_read")
    source = add_pwm_case(source, "xe_hwmon_write", "xe_hwmon_pwm_write", "xe_hwmon_curr_write")
    hwmon.write_text(source)
    PY

    ${python3}/bin/python3 ${../kernel/patch_xe_guc_pc.py} "$xeDir"

    grep -q 'pwm1_auto_point1_pwm' "$xeDir/xe_hwmon.c" \
      || { echo "fan patch did not add the expected xe hwmon interface" >&2; exit 1; }
    test -s "$xeDir/xe_gt_oc.h"
  '';

  buildPhase = ''
    runHook preBuild

    config=${kernel.configfile}
    if ! grep -qx 'CONFIG_DRM_XE=m' "$config"; then
      echo "xe-arc-pro: selected kernel must have CONFIG_DRM_XE=m" >&2
      exit 1
    fi

    build="$TMPDIR/kernel-build"
    mkdir -p "$build"
    cp -a ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/. "$build/"
    chmod -R u+w "$build"
    rm -f "$build/source"
    ln -s "$PWD" "$build/source"

    make -C "$PWD" \
      -j"$NIX_BUILD_CORES" \
      ${lib.escapeShellArgs kernelModuleMakeFlags} \
      "KBUILD_OUTPUT=$build" \
      "M=$PWD/drivers/gpu/drm/xe" \
      "INSTALL_MOD_PATH=$out" \
      INSTALL_MOD_DIR=extra \
      modules
    make -C "$PWD" \
      -j"$NIX_BUILD_CORES" \
      ${lib.escapeShellArgs kernelModuleMakeFlags} \
      "KBUILD_OUTPUT=$build" \
      "M=$PWD/drivers/gpu/drm/xe" \
      "INSTALL_MOD_PATH=$out" \
      INSTALL_MOD_DIR=extra \
      modules_install

    test -s drivers/gpu/drm/xe/xe.ko
    test -n "$(find "$out/lib/modules/${kernel.modDirVersion}/extra" \
      -maxdepth 1 -name 'xe.ko*' -print -quit)"
    runHook postBuild
  '';

  dontConfigure = true;
  dontInstall = true;

  enableParallelBuilding = true;
  dontPatchELF = true;
  dontStrip = true;

  meta = {
    description = "Intel xe driver with Arc Pro fan control and overclock sysfs support";
    license = lib.licenses.gpl2Only;
    platforms = [ "x86_64-linux" ];
  };
}
