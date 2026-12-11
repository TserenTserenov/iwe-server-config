# SPDX-License-Identifier: Apache-2.0
#
# modules/github-app-agents.nix — GitHub access for agents on this host through a GitHub App
# (WP-544 Ф28, 11.12.2026).
#
# Agents used to act on GitHub with the owner's personal login (admin scopes) and SSH key.
# Instead they get one-hour installation tokens of a dedicated GitHub App that has no
# administration, secrets, environments or workflows permission, so an agent cannot remove
# branch protection or deploy approval, read repository secrets or change CI workflows.
#
# Provides two commands:
#   iwe-gh-app-token <owner>            installation token for a GitHub account or org (stdout)
#   iwe-gh-app-git-credential get       git credential helper (needs credential.useHttpPath)
# Tokens are cached per owner in ~/.cache/iwe-gh-app (mode 0700/0600) until 10 minutes
# before expiry. The private key is read from keyFile; later it moves to the Secrets Keeper.

{ config, lib, pkgs, ... }:

let
  cfg = config.tsekh.githubAppAgents;

  tokenScript = pkgs.writeShellScriptBin "iwe-gh-app-token" ''
    set -euo pipefail
    owner="''${1:?usage: iwe-gh-app-token <owner>}"
    owner_lc=$(printf '%s' "$owner" | ${pkgs.coreutils}/bin/tr '[:upper:]' '[:lower:]')
    cache_dir="''${HOME}/.cache/iwe-gh-app"
    cache="$cache_dir/$owner_lc.json"
    umask 077
    ${pkgs.coreutils}/bin/mkdir -p "$cache_dir"
    now=$(${pkgs.coreutils}/bin/date +%s)

    if [ -s "$cache" ]; then
      exp=$(${pkgs.jq}/bin/jq -r '.expires_epoch // 0' "$cache")
      if [ "$exp" -gt $((now + 600)) ]; then
        ${pkgs.jq}/bin/jq -r '.token' "$cache"
        exit 0
      fi
    fi

    b64url() { ${pkgs.openssl}/bin/openssl base64 -A | ${pkgs.coreutils}/bin/tr '+/' '-_' | ${pkgs.coreutils}/bin/tr -d '='; }
    header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
    payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "${toString cfg.appId}" | b64url)
    sig=$(printf '%s.%s' "$header" "$payload" | ${pkgs.openssl}/bin/openssl dgst -sha256 -sign "${cfg.keyFile}" | b64url)
    jwt="$header.$payload.$sig"
    api() { ${pkgs.curl}/bin/curl -fsS -H "Authorization: Bearer $jwt" -H "Accept: application/vnd.github+json" "$@"; }

    install_id=$(api "https://api.github.com/app/installations?per_page=100" \
      | ${pkgs.jq}/bin/jq -r --arg o "$owner_lc" '.[] | select((.account.login | ascii_downcase) == $o) | .id' | ${pkgs.coreutils}/bin/head -1)
    if [ -z "$install_id" ]; then
      echo "iwe-gh-app-token: the app is not installed on '$owner'" >&2
      exit 2
    fi

    resp=$(api -X POST "https://api.github.com/app/installations/$install_id/access_tokens")
    token=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.token // empty')
    expires_at=$(printf '%s' "$resp" | ${pkgs.jq}/bin/jq -r '.expires_at // empty')
    if [ -z "$token" ] || [ -z "$expires_at" ]; then
      echo "iwe-gh-app-token: GitHub did not issue a token for '$owner'" >&2
      exit 1
    fi
    expires_epoch=$(${pkgs.coreutils}/bin/date -d "$expires_at" +%s)
    ${pkgs.jq}/bin/jq -n --arg t "$token" --argjson e "$expires_epoch" '{token: $t, expires_epoch: $e}' > "$cache.tmp"
    ${pkgs.coreutils}/bin/mv "$cache.tmp" "$cache"
    printf '%s\n' "$token"
  '';

  credentialScript = pkgs.writeShellScriptBin "iwe-gh-app-git-credential" ''
    set -euo pipefail
    # git calls the helper with get/store/erase; only get answers, the others are no-ops.
    [ "''${1:-}" = "get" ] || exit 0
    host="" path=""
    while IFS= read -r line && [ -n "$line" ]; do
      case "$line" in
        host=*) host="''${line#host=}" ;;
        path=*) path="''${line#path=}" ;;
      esac
    done
    [ "$host" = "github.com" ] || exit 0
    owner="''${path%%/*}"
    if [ -z "$owner" ]; then
      echo "iwe-gh-app-git-credential: no repository path; set credential.useHttpPath=true" >&2
      exit 0
    fi
    token=$(${tokenScript}/bin/iwe-gh-app-token "$owner") || exit 0
    printf 'username=x-access-token\npassword=%s\n' "$token"
  '';
in
{
  options.tsekh.githubAppAgents = {
    enable = lib.mkEnableOption "GitHub access for agents through a GitHub App";
    appId = lib.mkOption {
      type = lib.types.int;
      description = "Numeric id of the GitHub App used by agents on this host.";
    };
    keyFile = lib.mkOption {
      type = lib.types.str;
      description = "Path to the App private key (PEM), readable by the agent user only.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ tokenScript credentialScript ];
  };
}
