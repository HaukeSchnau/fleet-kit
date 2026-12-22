{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
}:
let
  inherit (stdenv) hostPlatform;
  platform =
    "${hostPlatform.node.platform}-${hostPlatform.node.arch}"
    + lib.optionalString hostPlatform.isLinux (if hostPlatform.isMusl then "-musl" else "-gnu");
  name = "@tsrs/${platform}";

  # bun.lock has trailing commas, which builtins.fromJSON rejects.
  fromBunLock =
    name:
    let
      found = builtins.split "\n    \"${lib.escapeRegex name}\": \\[\"${lib.escapeRegex name}@([^\"]+)\", \"\", \\{[^}]*}, \"([^\"]+)\"]" (
        builtins.readFile ./bun.lock
      );
      entry =
        if builtins.length found == 3 then
          builtins.elemAt found 1
        else
          throw "tsrs.nix: bun.lock has no ${name}. Run `bun install --lockfile-only` beside this file.";
    in
    {
      version = builtins.elemAt entry 0;
      integrity = builtins.elemAt entry 1;
    };
  locked = fromBunLock name;
in
stdenv.mkDerivation {
  pname = "tsrs";
  inherit (locked) version;
  src = fetchurl {
    url = "https://registry.npmjs.org/${name}/-/${platform}-${locked.version}.tgz";
    hash = locked.integrity;
  };

  nativeBuildInputs = lib.optional hostPlatform.isLinux autoPatchelfHook;
  # The prebuilt binary links libgcc_s.so.1.
  buildInputs = lib.optional hostPlatform.isLinux stdenv.cc.cc.lib;
  # Stripping would invalidate the macOS binary's code signature, and macOS won't run it then.
  dontStrip = true;

  # The binary reads the lib.*.d.ts files beside it.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/tsrs $out/bin
    cp -r . $out/lib/tsrs
    ln -s $out/lib/tsrs/tsrs $out/bin/tsrs
    runHook postInstall
  '';
}
