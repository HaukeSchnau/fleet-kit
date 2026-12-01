# Reads nix-darwin's sshd_config text for fleet's SSH check: without comments, blank lines or
# indentation, with lowercase keywords. `first` gives a keyword's first value before any Match block,
# which sshd keeps. Every Match block, `Match All` too, can override it, so the check can only compare
# what a `Match User` block forces an account to run, and refuses other access settings in them.
lib: text:
let
  directive =
    line:
    let
      m = builtins.match "([A-Za-z]+)[ \t=]+([^#]*[^# \t])[ \t]*(#.*)?" line;
    in
    if m == null then
      null
    else
      {
        key = lib.toLower (lib.elemAt m 0);
        value = lib.elemAt m 1;
      };
  directives = lib.filter (d: d != null) (
    map directive (
      lib.filter (l: l != "" && !lib.hasPrefix "#" l) (map lib.trim (lib.splitString "\n" text))
    )
  );
  blocks =
    lib.foldl'
      (
        acc: d:
        if d.key == "match" then
          acc
          ++ [
            {
              criteria = d.value;
              directives = [ ];
            }
          ]
        else
          lib.init acc ++ [ (lib.last acc // { directives = (lib.last acc).directives ++ [ d ]; }) ]
      )
      [
        {
          criteria = null;
          directives = [ ];
        }
      ]
      directives;
  global = (lib.head blocks).directives;
  matches = lib.tail blocks;
  values = key: map (d: d.value) (lib.filter (d: d.key == key) global);

  # The keywords that decide who logs in and what a session runs.
  access = [
    "allowusers"
    "denyusers"
    "allowgroups"
    "denygroups"
    "passwordauthentication"
    "kbdinteractiveauthentication"
    "pubkeyauthentication"
    "authenticationmethods"
    "permitrootlogin"
    "authorizedkeysfile"
    "authorizedkeyscommand"
    "forcecommand"
  ];
  usersOf = b: builtins.match "[Uu][Ss][Ee][Rr][ \t]+([^ \t]+)" b.criteria;
  forcedIn = b: lib.findFirst (d: d.key == "forcecommand") null b.directives;
in
{
  inherit values;
  first =
    key:
    let
      v = values key;
    in
    if v == [ ] then null else lib.head v;
  # Accounts that a `Match User` block forces a command for, and the command.
  forced = lib.listToAttrs (
    lib.concatMap (
      b:
      let
        f = forcedIn b;
        users = usersOf b;
      in
      lib.optionals (f != null && users != null) (
        map (u: lib.nameValuePair u f.value) (lib.splitString "," (lib.head users))
      )
    ) matches
  );
  # Access settings in a Match block, apart from a `Match User` block's forced command, and a forced
  # command for every account.
  scoped =
    lib.concatMap (
      b:
      map (d: "${d.key} in Match ${b.criteria}") (
        lib.filter (
          d: lib.elem d.key access && !(d.key == "forcecommand" && usersOf b != null)
        ) b.directives
      )
    ) matches
    ++ lib.optional (values "forcecommand" != [ ]) "forcecommand for every account";
}
