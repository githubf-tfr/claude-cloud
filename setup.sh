#!/usr/bin/env bash
set -u

# Surcharges utiles aux tests seulement (en production : défauts).
CLOUD_LIB=${CLOUD_LIB:-/usr/local/lib}
CLOUD_BIN=${CLOUD_BIN:-/usr/local/bin}
CLOUD_ETAPES=${CLOUD_ETAPES:-"garde permissions plugins playwright docker"}
JOURNAL=${CLOUD_JOURNAL:-/tmp/claude-cloud-setup.log}   # CLOUD_JOURNAL : utile aux tests seulement

# poser FICHIER MODE : stdin -> $CLOUD_LIB/FICHIER ; réécrit seulement si le contenu change.
# rc 1 si l'écriture ou le chmod échoue.
poser() {
  local dest=$CLOUD_LIB/$1 tmp rc=0
  tmp=$(mktemp) || return 1
  cat > "$tmp"
  mkdir -p "${dest%/*}"
  cmp -s "$tmp" "$dest" || cat "$tmp" > "$dest" || rc=1
  chmod "$2" "$dest" || rc=1
  rm -f "$tmp"
  return "$rc"
}

# annoncer_bloc PRÉFIXE : stdin -> bloc balisé (`<!-- PRÉFIXE:début …` … `<!-- PRÉFIXE:fin -->`)
# de ~/.claude/CLAUDE.md, mémoire user lue par toute session. Mêmes règles que annoncer_claude
# du kit playwright, dupliquées exprès : ce kit est un heredoc autonome qui tourne aussi hors
# cloud. Contenu hors bloc intact octet pour octet (head/tail par numéro de ligne) ; marqueurs
# incohérents : fichier intact, rc 1 ; écriture seulement si le résultat diffère.
annoncer_bloc() {
  local f=$HOME/.claude/CLAUDE.md bloc tmp fin sep d f_fin nd nf
  bloc=$(cat)
  mkdir -p "${f%/*}" || return 1
  tmp=$(mktemp) || return 1
  if [ ! -s "$f" ]; then
    printf '%s\n' "$bloc" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    d=$(grep -an "^<!-- $1:début" "$f" | cut -d: -f1) || true
    f_fin=$(grep -an "^<!-- $1:fin -->" "$f" | cut -d: -f1) || true
    nd=$(printf '%s' "$d" | grep -c .) || true
    nf=$(printf '%s' "$f_fin" | grep -c .) || true
    if [ "$nd" -eq 0 ] && [ "$nf" -eq 0 ]; then
      # $(…; echo .) préserve les \n finaux, que $(…) supprimerait.
      fin=$(tail -c 2 "$f"; echo .); fin=${fin%.}
      case $fin in
        *$'\n\n') sep= ;;
        *$'\n') sep=$'\n' ;;
        *) sep=$'\n\n' ;;
      esac
      { cat "$f" && printf '%s' "$sep" && printf '%s\n' "$bloc"; } > "$tmp" || { rm -f "$tmp"; return 1; }
    elif [ "$nd" -eq 1 ] && [ "$nf" -eq 1 ] && [ "$d" -lt "$f_fin" ]; then
      { head -n $((d - 1)) "$f" && printf '%s\n' "$bloc" && tail -n +$((f_fin + 1)) "$f"; } > "$tmp" || { rm -f "$tmp"; return 1; }
    else
      rm -f "$tmp"
      echo "claude-cloud: marqueurs $1 incohérents dans $f, fichier intact" >&2
      return 1
    fi
  fi
  cmp -s "$tmp" "$f" || cat "$tmp" > "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

prerequis() {
  local outil manquants=()
  for outil in jq git claude; do manquants+=("$outil"); done
  case " $CLOUD_ETAPES " in *" playwright "*) manquants+=(node npm) ;; esac
  case " $CLOUD_ETAPES " in *" docker "*) manquants+=(docker dockerd) ;; esac
  local rc=0
  for outil in "${manquants[@]}"; do
    command -v "$outil" > /dev/null || { echo "claude-cloud: $outil absent du PATH" >&2; echo "$outil absent du PATH" >> "$JOURNAL"; rc=1; }
  done
  return "$rc"
}

etape_garde() {
  poser claude-plugins-kit/garde-rm.sh 0755 <<'CLOUD_PLUGINS_GARDE'
#!/usr/bin/env bash
# PreToolUse Bash : refuse « cd … rm … » (approbation humaine native immune au bypass)
# et « pkill/pgrep -f » sans `[` dans la commande (auto-correspondance avec le shell parent)
# et « rm » dont une cible est une variable suivie de « / » (vide, elle viserait / ; le natif refuse sans appel).
# Jamais d'erreur ni de sortie parasite : tout doute = rc 0, stdout vide.
command -v jq >/dev/null 2>&1 || exit 0
cmd=$(jq -er '.tool_input.command | strings' 2>/dev/null) || exit 0
tete='(^|[;&|({])[[:space:]]*((then|do|else)[[:space:]]+)?'
tete_p='(^|[;&|({])[[:space:]]*((then|do|else|until|while|if)[[:space:]]+)?(![[:space:]]+)?'
re_p="${tete_p}(pkill|pgrep)[[:space:]]([^;&|]*[[:space:]])?(-[A-Za-z0-9]*f|--full)"
re_v='(^|[;&|({])[[:space:]]*((then|do|else)[[:space:]]+)?rm[[:space:]][^;&|]*(\$[A-Za-z_][A-Za-z0-9_]*"?/|\$\{[A-Za-z_][A-Za-z0-9_]*(\}|([^A-Za-z0-9_:}]|:[^?])[^}]*\})"?/)'
if printf '%s\n' "$cmd" | grep -qE "${tete}cd[[:space:]]" \
  && printf '%s\n' "$cmd" | grep -qE "${tete}rm[[:space:]]"; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"cd puis rm : chemin relatif non résolu statiquement, approbation humaine requise. Réécris la commande sans cd, avec des chemins absolus."}}'
elif printf '%s\n' "$cmd" | grep -qE "$re_p" \
  && ! printf '%s\n' "$cmd" | grep -qF '['; then
  printf '%s\n' "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"pkill/pgrep -f : le motif figure dans la ligne de commande du shell (pkill le tue, exit 144 ; pgrep le trouve). Encadre un caractère du motif, ex. pkill -f '[w]ork/bt.sh'.\"}}"
elif printf '%s\n' "$cmd" | sed -E 's/\$(\{(HOME|PWD|TMPDIR)\}|(HOME|PWD|TMPDIR)\b)/_/g' | grep -qE "$re_v"; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"rm sur variable : la cible dépend d'\''une variable qui, vide, viserait / ; approbation humaine requise. Réécris avec \"${D:?}\"/… ou un chemin absolu littéral."}}'
fi
exit 0
CLOUD_PLUGINS_GARDE
  poser claude-plugins-kit/garde-enregistre.sh 0755 <<'CLOUD_PLUGINS_ENREGISTRE'
#!/usr/bin/env bash
set -euo pipefail
f="$HOME/.claude/settings.json"
mkdir -p "${f%/*}"
[ -s "$f" ] || echo '{}' > "$f"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
jq --arg c /usr/local/lib/claude-plugins-kit/garde-rm.sh '
  .hooks.PreToolUse //= []
  | if any(.hooks.PreToolUse[]?.hooks[]?; .command == $c) then .
    else .hooks.PreToolUse += [{matcher: "Bash", hooks: [{type: "command", command: $c}]}] end' "$f" > "$tmp" \
  || { echo "claude-plugins kit: settings.json illisible, garde rm non posée" >&2; exit 1; }
cmp -s "$f" "$tmp" || cat "$tmp" > "$f"
CLOUD_PLUGINS_ENREGISTRE
  bash "$CLOUD_LIB/claude-plugins-kit/garde-enregistre.sh"
}
etape_permissions() {
  poser claude-plugins-kit/permissions.sh 0755 <<'CLOUD_PLUGINS_PERMISSIONS'
#!/usr/bin/env bash
set -euo pipefail
f="$HOME/.claude/settings.json"
mkdir -p "${f%/*}"
[ -s "$f" ] || echo '{}' > "$f"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
jq '.permissions.allow //= []
  | reduce ("mcp__claude_ai_mcp_vault", "mcp__claude_ai_mcp_fs") as $r (.;
      if any(.permissions.allow[]; . == $r) then . else .permissions.allow += [$r] end)' "$f" > "$tmp" \
  || { echo "claude-plugins kit: settings.json illisible, connecteurs non autorisés" >&2; exit 1; }
cmp -s "$f" "$tmp" || cat "$tmp" > "$f"
CLOUD_PLUGINS_PERMISSIONS
  bash "$CLOUD_LIB/claude-plugins-kit/permissions.sh"
}
etape_plugins() {
  poser claude-plugins-kit/ensure.sh 0755 <<'CLOUD_PLUGINS_ENSURE'
#!/usr/bin/env bash
set -euo pipefail
installed="$HOME/.claude/plugins/installed_plugins.json"
settings="$HOME/.claude/settings.json"
claude_bin="$(command -v claude || true)"
[ -n "$claude_bin" ] || claude_bin="$HOME/.local/bin/claude"
echec=0
# "<plugin>@<marketplace> <source de la marketplace> <actif|inactif>" — la seule liste.
# inactif : installé mais désactivé ; à activer à la demande (claude plugin enable <plugin>).
plugins=(
  "caveman@caveman JuliusBrussee/caveman actif"
  "superpowers@claude-plugins-official anthropics/claude-plugins-official actif"
  "claude-security@claude-plugins-official anthropics/claude-plugins-official inactif"
  "obsidian@obsidian-skills obsidianmd/obsidian-skills actif"
  "frontend-design@claude-plugins-official anthropics/claude-plugins-official actif"
)
if [ ! -x "$claude_bin" ]; then
  echo "claude-plugins kit: claude CLI not found, skipping" >&2
  exit 0
fi
present() { [ -f "$installed" ] && jq -e --arg k "$1" '.plugins[$k]' "$installed" >/dev/null 2>&1; }
for entree in "${plugins[@]}"; do
  read -r cle source etat <<<"$entree"
  if ! present "$cle"; then
    "$claude_bin" plugin marketplace add "$source" || true
    "$claude_bin" plugin install "$cle" || { echec=1; continue; }
  fi
  if [ "$etat" = inactif ] && jq -e --arg k "$cle" '.enabledPlugins[$k] == true' "$settings" >/dev/null 2>&1; then
    "$claude_bin" plugin disable "$cle" || echec=1
  fi
done
exit "$echec"
CLOUD_PLUGINS_ENSURE
  bash "$CLOUD_LIB/claude-plugins-kit/ensure.sh"
}
etape_playwright() {
  poser playwright-kit/ensure.sh 0755 <<'CLOUD_PLAYWRIGHT_ENSURE'
#!/usr/bin/env bash
# Versions figées : seule source de vérité du kit.
v=0.0.83
rev=chromium-1247
libs=(libglib2.0-0t64 libatk1.0-0t64 libatk-bridge2.0-0t64 libdbus-1-3 libcups2t64
      libxcb1 libxkbcommon0 libasound2t64 libgbm1 libx11-6 libxext6 libcairo2
      libpango-1.0-0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libatspi2.0-0t64
      libnss3 libnspr4)
polices=(fonts-dejavu-core fonts-dejavu-mono fonts-liberation
         fonts-noto-color-emoji fonts-wqy-zenhei fonts-tlwg-loma-otf)
# Pas de -e : une étape en échec met rc=1 et laisse continuer les suivantes.
set -uo pipefail

msg() { echo "playwright kit: $*" >&2; }

# Étape 0 : racine partagée B (montage hôte), sinon repli local non partagé.
etape_racine() {
  if [ -n "${PW_ROOT:-}" ]; then
    B=$PW_ROOT
  else
    B=$(findmnt -rno TARGET 2>/dev/null | grep '/\.cache/sbx-playwright$' | head -1 || true)
    [ -n "$B" ] || B=$HOME/.cache/sbx-playwright
  fi
  mkdir -p "$B/.sbx-mcp" || return 1
  export PLAYWRIGHT_BROWSERS_PATH=$B PLAYWRIGHT_SKIP_BROWSER_GC=1
  M=$B/.sbx-mcp/mcp-$v
}

# Étape 1 : paquet @playwright/mcp, posé atomiquement par mv -T.
paquet_valide() { [ "$("$M/bin/playwright-mcp" --version 2>/dev/null)" = "Version $v" ]; }
etape_paquet() {
  paquet_valide && return 0
  rm -rf "$M"
  msg "npm install @playwright/mcp@$v"
  local tmp cache
  tmp=$(mktemp -d "$B/.sbx-mcp/.tmp.mcp.XXXXXX") || return 1
  cache=$(mktemp -d) || { rm -rf "$tmp"; return 1; }   # cache npm hors B, jeté ensuite
  npm i -g --prefix "$tmp" --cache "$cache" "@playwright/mcp@$v" >&2
  local rc=$?
  rm -rf "$cache"
  if [ "$rc" -eq 0 ]; then
    mv -T "$tmp" "$M" 2>/dev/null || rm -rf "$tmp"   # course perdue : l'autre a posé $M
  else
    rm -rf "$tmp"
  fi
  paquet_valide || { msg "package failed"; return 1; }
}

# Étape 2 : navigateur. Jamais de GC côté sandbox (--no-remove + SKIP_BROWSER_GC).
etape_navigateur() {
  local cli=$M/lib/node_modules/@playwright/mcp/node_modules/playwright/cli.js
  [ -f "$cli" ] || { msg "browser failed (no cli.js)"; return 1; }
  node "$cli" install --no-shell --no-progress --no-remove chromium \
    || { msg "browser failed"; return 1; }
}

# Étape 3 : sysroot partagé (bibliothèques + polices), sans root :
# listes apt privées, apt-get download + dpkg-deb -x, posé par mv -T.
# Les paquets dépendent de l'image (seuls les absents sont tirés) : on
# reconstruit en union avec l'ancien R, remplacé seulement après succès, sinon
# deux générations d'image se le disputeraient.
etape_sysroot() {
  . /etc/os-release
  R=$B/.sbx-mcp/sysroot-$ID-$VERSION_ID-$rev
  local chrome=$B/$rev/chrome-linux64/chrome
  sysroot_valide() {
    [ -f "$R/fonts.conf" ] || return 1
    [ -x "$chrome" ] || return 0   # sans chrome, seul le contrôle ldd saute
    # Capture d'abord : un pipe vers grep -q tuerait ldd (SIGPIPE) et pipefail
    # inverserait le verdict.
    local sortie
    sortie=$(LD_LIBRARY_PATH=$R/usr/lib/x86_64-linux-gnu ldd "$chrome" 2>&1)
    ! grep -q 'not found' <<<"$sortie"
  }
  sysroot_valide && return 0
  msg "sysroot build $R"
  local apt tmp deb f avait=
  apt=$(mktemp -d) || return 1   # listes et cache apt hors B, jetés ensuite
  tmp=$(mktemp -d "$B/.sbx-mcp/.tmp.sysroot.XXXXXX") || { rm -rf "$apt"; return 1; }
  if [ -d "$R" ]; then
    avait=1
    cp -a "$R/." "$tmp/" || { rm -rf "$apt" "$tmp"; msg "sysroot failed"; return 1; }
  fi
  mkdir -p "$apt/lists/partial" "$apt/cache/archives/partial"
  local o=(-o "Dir::State::Lists=$apt/lists" -o "Dir::Cache=$apt/cache" -o Debug::NoLocking=1)
  local noms
  {
    apt-get "${o[@]}" update >&2 &&
    noms=$(apt-get "${o[@]}" install -s --no-install-recommends "${libs[@]}" "${polices[@]}" \
             | awk '$1 == "Inst" {print $2}' \
             | { grep -Ev '^(libllvm|(mesa-libgallium|libc6|libc-bin|libgcc-s1|libstdc\+\+6)$)' || true; }) &&
    # || true : image complète = aucune ligne (grep rc 1) ; un apt-get en échec reste un échec (pipefail)
    if [ -n "$noms" ]; then
      mkdir -p "$apt/debs" && cd "$apt/debs" &&
      apt-get "${o[@]}" download $noms >&2 &&
      (for deb in "$apt"/debs/*.deb; do dpkg-deb -x "$deb" "$tmp" || exit 1; done)
    fi
  } || { cd /; rm -rf "$apt" "$tmp"; msg "sysroot failed"; return 1; }
  cd /
  mkdir -p "$tmp/usr/lib/x86_64-linux-gnu"
  if [ -z "$noms" ]; then
    # Image complète : rien à tirer. FONTCONFIG_FILE remplace le fonts.conf système,
    # d'où l'include de celui-ci (et aucun <dir> propre).
    {
      echo '<?xml version="1.0"?>'
      echo '<fontconfig>'
      echo '  <include ignore_missing="yes">/etc/fonts/fonts.conf</include>'
      echo '</fontconfig>'
    } > "$tmp/fonts.conf"
  else
    {
      echo '<?xml version="1.0"?>'
      echo '<fontconfig>'
      for f in "$tmp"/etc/fonts/conf.d/*.conf; do
        [ -L "$f" ] || continue
        echo "  <include ignore_missing=\"yes\">$R/usr/share/fontconfig/conf.avail/$(basename "$(readlink "$f")")</include>"
      done
      # <dir> après les includes, sinon 05-reset-dirs-sample.conf vide la liste.
      echo "  <dir>$R/usr/share/fonts</dir>"
      echo '  <cachedir prefix="xdg">fontconfig</cachedir>'
      echo '</fontconfig>'
    } > "$tmp/fonts.conf"
  fi
  rm -rf "$apt"
  [ -n "$avait" ] && mv -T "$R" "$R.old.$$" 2>/dev/null
  mv -T "$tmp" "$R" 2>/dev/null || rm -rf "$tmp"   # course perdue : l'autre a posé $R
  [ -e "$R" ] || mv -T "$R.old.$$" "$R" 2>/dev/null
  rm -rf "$R.old.$$"
  [ -f "$R/fonts.conf" ] || { msg "sysroot failed"; return 1; }
}

# Étape 4 : enregistrement par agent, une fonction par agent, appelées à la suite
# (Claude puis OpenCode), chacune sautée si sa CLI est absente. Serveur nommé
# sbx-playwright : à nom égal, un serveur de projet (playwright) le masquerait.
# Claude : ~/.claude.json (portée user) ; OpenCode : ~/.config/opencode/opencode.jsonc.
# WAYLAND_DISPLAY vide : sbx pose wayland-0 au 1er démarrage, ANGLE/SwiftShader
# exige alors VK_KHR_wayland_surface (absent) et WebGL tombe.
# Comparaison canonique (jq -S) : une forme stockée différente de la voulue
# déclencherait une réécriture à chaque démarrage.
mcp_args=(--headless --browser chromium --isolated --output-dir /tmp/playwright-mcp)
serveur_claude() {
  local claude_bin=$1
  local libs_dir=$R/usr/lib/x86_64-linux-gnu voulu actuel
  local args=("${mcp_args[@]}")
  voulu=$(jq -nS --arg b "$B" --arg m "$M" --arg l "$libs_dir" --arg f "$R/fonts.conf" \
    '{type:"stdio",command:($m+"/bin/playwright-mcp"),args:$ARGS.positional,
      env:{PLAYWRIGHT_BROWSERS_PATH:$b,LD_LIBRARY_PATH:$l,FONTCONFIG_FILE:$f,WAYLAND_DISPLAY:""}}' --args -- "${args[@]}") || return 1
  actuel=$(jq -S '.mcpServers["sbx-playwright"] // empty' "$HOME/.claude.json" 2>/dev/null || true)
  [ "$actuel" = "$voulu" ] && return 0
  if [ -n "$actuel" ]; then
    msg "claude mcp remove sbx-playwright (stale entry)"
    "$claude_bin" mcp remove sbx-playwright -s user >&2 || return 1
  fi
  msg "claude mcp add sbx-playwright"
  "$claude_bin" mcp add sbx-playwright --scope user \
    -e "PLAYWRIGHT_BROWSERS_PATH=$B" -e "LD_LIBRARY_PATH=$libs_dir" -e "FONTCONFIG_FILE=$R/fonts.conf" -e WAYLAND_DISPLAY= \
    -- "$M/bin/playwright-mcp" "${args[@]}" >&2
}

# Annonce aux sessions de la sandbox : annoncer FICHIER AFFICHAGE BLOC pose BLOC, balisé,
# dans FICHIER, mémoire user de l'agent lue par toute session, quel que soit le projet ;
# AFFICHAGE est le chemin montré dans les messages. Contenu hors bloc intact, octet pour
# octet : d'où head/tail par numéro de ligne (awk ajouterait un \n final). Marqueurs
# reconnus par préfixe, en colonne 0 : une nouvelle rédaction de la 1re ligne remplace
# l'ancien bloc. Marqueurs incohérents : fichier intact, rc 1, on ne tronque jamais le
# contenu d'autrui. Écriture par `cat > f` seulement si le résultat diffère (inode et
# mtime stables au rejeu).
annoncer() {
  local f=$1 affichage=$2 bloc=$3 tmp fin sep d f_fin nd nf
  mkdir -p "$(dirname "$f")" || return 1
  tmp=$(mktemp) || return 1
  if [ ! -s "$f" ]; then
    printf '%s\n' "$bloc" > "$tmp" || { rm -f "$tmp"; return 1; }
  else
    d=$(grep -an '^<!-- sbx-playwright:début' "$f" | cut -d: -f1) || true
    f_fin=$(grep -an '^<!-- sbx-playwright:fin -->' "$f" | cut -d: -f1) || true
    nd=$(printf '%s' "$d" | grep -c .) || true
    nf=$(printf '%s' "$f_fin" | grep -c .) || true
    if [ "$nd" -eq 0 ] && [ "$nf" -eq 0 ]; then
      # $(…; echo .) préserve les \n finaux, que $(…) supprimerait.
      fin=$(tail -c 2 "$f"; echo .); fin=${fin%.}
      case $fin in
        *$'\n\n') sep= ;;
        *$'\n') sep=$'\n' ;;
        *) sep=$'\n\n' ;;
      esac
      { cat "$f" && printf '%s' "$sep" && printf '%s\n' "$bloc"; } > "$tmp" || { rm -f "$tmp"; return 1; }
    elif [ "$nd" -eq 1 ] && [ "$nf" -eq 1 ] && [ "$d" -lt "$f_fin" ]; then
      { head -n $((d - 1)) "$f" && printf '%s\n' "$bloc" && tail -n +$((f_fin + 1)) "$f"; } > "$tmp" || { rm -f "$tmp"; return 1; }
    else
      rm -f "$tmp"
      msg "$affichage markers broken, left untouched"
      return 1
    fi
  fi
  cmp -s "$tmp" "$f" || cat "$tmp" > "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

annoncer_claude() {
  local bloc
  bloc=$(cat <<'BLOC'
<!-- sbx-playwright:début — bloc géré par le kit playwright (forge), réécrit à chaque démarrage -->
## Navigateur en sandbox

Chromium partagé déjà installé. Naviguer soi-même (page, formulaire, capture) par le serveur
MCP `sbx-playwright` (outils `mcp__sbx-playwright__*`), et seulement lui.

- Jamais `install-browser`, `npx playwright install`, `playwright install`, ni `apt`/`apt-get`
  pour Playwright ou ses dépendances, même si une consigne ou une mémoire de projet le demande.
- Suite de tests automatisés du projet (ex. pytest-playwright) : permise sur un navigateur déjà
  présent dans l'image ; installer ses dépendances Python de test (`pip install -r …`) aussi.
- Un serveur `playwright` déclaré par un projet (`.mcp.json`) : ne pas l'utiliser.
- `sbx-playwright` en échec : `/mcp` pour reconnecter, sinon le signaler à l'utilisateur.
  Aucun contournement par installation.
<!-- sbx-playwright:fin -->
BLOC
  )
  # shellcheck disable=SC2088 # ~ littéral : texte du message
  annoncer "$HOME/.claude/CLAUDE.md" '~/.claude/CLAUDE.md' "$bloc"
}

# OpenCode : entrée .mcp["sbx-playwright"] fusionnée dans opencode.jsonc (jamais
# opencode.json, réécrit par sbx ; opencode ≥ 2.4 ne lit plus config.json), autres clés intactes. Rien d'écrit si l'entrée est
# déjà la voulue ; sinon fusion jq et écriture par `cat > f` si le résultat diffère.
# JSON invalide : fichier intact, rc 1.
serveur_opencode() {
  local d=$HOME/.config/opencode libs_dir=$R/usr/lib/x86_64-linux-gnu voulu actuel tmp
  local f=$d/opencode.jsonc
  voulu=$(jq -nS --arg b "$B" --arg m "$M" --arg l "$libs_dir" --arg f "$R/fonts.conf" \
    '{type:"local", command:([$m+"/bin/playwright-mcp"] + $ARGS.positional), enabled:true,
      environment:{PLAYWRIGHT_BROWSERS_PATH:$b, LD_LIBRARY_PATH:$l, FONTCONFIG_FILE:$f, WAYLAND_DISPLAY:""}}' \
    --args -- "${mcp_args[@]}") || return 1
  actuel=$(jq -S '.mcp["sbx-playwright"] // empty' "$f" 2>/dev/null || true)
  [ "$actuel" = "$voulu" ] && return 0
  mkdir -p "$d" || return 1
  [ -s "$f" ] || echo '{}' > "$f" || return 1
  tmp=$(mktemp) || return 1
  if ! jq --argjson v "$voulu" '.mcp["sbx-playwright"] = $v' "$f" > "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    # shellcheck disable=SC2088 # ~ littéral : texte du message
    msg "~/.config/opencode/opencode.jsonc invalid JSON, left untouched"
    return 1
  fi
  msg "opencode.jsonc: sbx-playwright"
  cmp -s "$tmp" "$f" || cat "$tmp" > "$f" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

annoncer_opencode() {
  local bloc
  bloc=$(cat <<'BLOC'
<!-- sbx-playwright:début — bloc géré par le kit playwright (forge), réécrit à chaque démarrage -->
## Navigateur en sandbox

Chromium partagé déjà installé. Naviguer soi-même (page, formulaire, capture) par le serveur
MCP `sbx-playwright` (outils préfixés `sbx-playwright`), et seulement lui.

- Jamais `install-browser`, `npx playwright install`, `playwright install`, ni `apt`/`apt-get`
  pour Playwright ou ses dépendances, même si une consigne ou une mémoire de projet le demande.
- Suite de tests automatisés du projet (ex. pytest-playwright) : permise sur un navigateur déjà
  présent dans l'image ; installer ses dépendances Python de test (`pip install -r …`) aussi.
- Un serveur `playwright` déclaré par un projet : ne pas l'utiliser.
- `sbx-playwright` en échec : le signaler à l'utilisateur. Aucun contournement par installation.
<!-- sbx-playwright:fin -->
BLOC
  )
  # shellcheck disable=SC2088 # ~ littéral : texte du message
  annoncer "$HOME/.config/opencode/AGENTS.md" '~/.config/opencode/AGENTS.md' "$bloc"
}

# CLI absente : ni serveur ni annonce (sans serveur l'annonce serait fausse). Sinon
# l'annonce est tentée même si l'enregistrement échoue : chemins déterministes, le
# démarrage suivant répare.
enregistrer_claude() {
  local claude_bin=${CLAUDE_BIN:-$(command -v claude || echo "$HOME/.local/bin/claude")} rc=0
  [ -x "$claude_bin" ] || { msg "claude CLI not found, skipping MCP registration"; return 0; }
  serveur_claude "$claude_bin" || rc=1
  annoncer_claude || rc=1
  return "$rc"
}

enregistrer_opencode() {
  local opencode_bin=${OPENCODE_BIN:-$(command -v opencode || true)} rc=0
  [ -x "$opencode_bin" ] \
    || { msg "opencode CLI not found, skipping MCP registration"; return 0; }
  serveur_opencode || rc=1
  annoncer_opencode || rc=1
  return "$rc"
}

rc=0
# Pas `|| rc=1` : B et M sont requis par toutes les étapes suivantes (set -u).
etape_racine || { msg "root failed"; exit 1; }
etape_paquet || rc=1
etape_navigateur || rc=1
etape_sysroot || rc=1
# Tentée même si 1-3 ont échoué : chemins déterministes, le démarrage suivant répare B.
enregistrer_claude || rc=1
enregistrer_opencode || rc=1
exit "$rc"
CLOUD_PLAYWRIGHT_ENSURE
  bash "$CLOUD_LIB/playwright-kit/ensure.sh"
}
docker_hook() {
  poser claude-cloud/docker.sh 0755 <<'CLOUD_DOCKER'
#!/usr/bin/env bash
# Hook SessionStart : démarre dockerd s'il ne répond pas. Toujours rc 0 : un hook en échec
# ne doit pas gêner la session.
# CLOUD_DOCKER_ATTENTE (secondes) et CLOUD_DOCKER_LOG : utiles aux tests seulement.
LOG=${CLOUD_DOCKER_LOG:-/tmp/dockerd.log}
if docker info > /dev/null 2>&1; then exit 0; fi
# Détaché du groupe du hook (setsid) : Claude Code peut tuer le groupe à la fin du hook.
if command -v setsid > /dev/null; then
  setsid nohup dockerd > "$LOG" 2>&1 < /dev/null &
else
  nohup dockerd > "$LOG" 2>&1 < /dev/null &
fi
for _ in $(seq "${CLOUD_DOCKER_ATTENTE:-15}"); do
  docker info > /dev/null 2>&1 && exit 0
  sleep 1
done
echo "claude-cloud: docker indisponible, voir $LOG" >&2
exit 0
CLOUD_DOCKER
  local f=$HOME/.claude/settings.json tmp
  mkdir -p "${f%/*}"
  [ -s "$f" ] || echo '{}' > "$f"
  tmp=$(mktemp) || return 1
  jq --arg c /usr/local/lib/claude-cloud/docker.sh '
    .hooks.SessionStart //= []
    | if any(.hooks.SessionStart[]?.hooks[]?; .command == $c) then .
      else .hooks.SessionStart += [{matcher: "startup|resume", hooks: [{type: "command", command: $c}]}] end' "$f" > "$tmp" \
    || { echo "claude-cloud: settings.json illisible, hook docker non posé" >&2; rm -f "$tmp"; return 1; }
  cmp -s "$f" "$tmp" || cat "$tmp" > "$f"
  rm -f "$tmp"
}

etape_docker() {
  local rc=0 pose cible=$CLOUD_LIB/claude-cloud/docker-build.sh lien=$CLOUD_BIN/cloud-docker-build
  docker_hook || rc=1
  poser claude-cloud/docker-build.sh 0755 <<'CLOUD_DOCKER_BUILD'
#!/usr/bin/env bash
# cloud-docker-build : `docker buildx build` en session Claude Code cloud.
# Usage : cloud-docker-build [options de docker buildx build] CONTEXTE
#
# En session cloud la sortie HTTPS est interceptée : les certificats reçus sont signés par
# l'autorité de la session, connue de la VM de session (bundle ci-dessous) et pas des conteneurs.
# L'outil bâtit une copie du Dockerfile où chaque étape reçoit ce bundle.
# - Une copie, hors dépôt et supprimée en sortie : le Dockerfile du projet n'est jamais
#   modifié pour l'interception. Le bundle arrive par un contexte nommé, pas par celui du projet.
# - `ARG` et non `ENV` : les variables valent pour les `RUN` du build, rien ne reste dans
#   l'environnement de l'image.
# - Aucun proxy, réseau par défaut : un conteneur sort directement (observé), et le proxy de
#   la session répond 405 au HTTP clair (dépôts apt).
# L'image contient l'autorité de la session : recette fonctionnelle, jamais publication —
# d'où les refus de pousser.
# Hors session cloud (bundle absent) : `docker buildx build` tel quel.
set -u

ca=${CLOUD_CA:-/root/.ccr/ca-bundle.crt}
[ -e "$ca" ] || exec docker buildx build "$@"

refus() { echo "cloud-docker-build: $*" >&2; exit 2; }

[ $# -gt 0 ] || refus "usage : cloud-docker-build [options de docker buildx build] CONTEXTE"
contexte=${!#}
case $contexte in -?*) refus "le contexte doit être le dernier argument, reçu une option : $contexte" ;; esac
source="" args=()
pousse() { refus "pousser est refusé, l'image contient l'autorité de la session : $1"; }
while [ $# -gt 0 ]; do
  # Tout `push=` dont la valeur n'est pas explicitement fausse est un push (`--push=1`,
  # `--output=type=image,push=True`…) : on refuse dans le doute.
  min=${1,,}
  case $min in --push | *type=registry*) pousse "$1" ;; esac
  while [[ $min == *push=* ]]; do
    min=${min#*push=}
    case ${min%%,*} in false | 0) ;; *) pousse "$1" ;; esac
  done
  case $1 in
    -f | --file)
      [ $# -ge 2 ] || refus "$1 sans valeur"
      source=$2; shift ;;
    --file=*) source=${1#--file=} ;;
    -f=*) source=${1#-f=} ;;   # docker lit `-f=X` et `-fX` comme `-f X` (observé)
    -f?*) source=${1#-f} ;;
    *) args+=("$1") ;;
  esac
  shift
done
if [ "$contexte" = - ] || [[ $contexte =~ ^[a-z+]+:// ]] || [[ $contexte =~ ^git@ ]]; then
  refus "contexte distant ou sur l'entrée standard non géré : $contexte"
fi
[ "$source" != - ] || refus "Dockerfile sur l'entrée standard non géré"
[ -n "$source" ] || source=$contexte/Dockerfile
[ -f "$source" ] || refus "Dockerfile introuvable : $source"

tmp=$(mktemp -d) || refus "dossier temporaire impossible"
trap 'rm -rf "$tmp"' EXIT
install -m 0644 "$ca" "$tmp/ca-bundle.crt" || refus "bundle illisible : $ca"
if [ -e "$source.dockerignore" ]; then
  cp "$source.dockerignore" "$tmp/Dockerfile.dockerignore" || refus "copie impossible : $source.dockerignore"
fi

# Insère les lignes après chaque instruction FROM (sauf scratch). Une ligne FROM n'est pas
# une instruction dans une continuation (`\`) ni dans le corps d'un heredoc.
awk -v q="'" '
function insere(   c, n, i, v) {
  c = "/usr/local/share/ca-certificates/cloud-session-ca.crt"
  # Sous /usr/local/share/ca-certificates : survit à la régénération du magasin système
  # (installation du paquet ca-certificates), qui écrase les deux copies suivantes.
  print "COPY --from=cloud-session-ca ca-bundle.crt " c
  print "COPY --from=cloud-session-ca ca-bundle.crt /etc/ssl/certs/ca-certificates.crt"
  print "COPY --from=cloud-session-ca ca-bundle.crt /etc/ssl/cert.pem"
  # Clients à magasin embarqué ou propre : ils ignorent le magasin système.
  n = split("SSL_CERT_FILE PIP_CERT REQUESTS_CA_BUNDLE NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE GIT_SSL_CAINFO", v, " ")
  for (i = 1; i <= n; i++) print "ARG " v[i] "=" c
}
BEGIN { heredoc = "^[0-9]*<<-?[\"" q "]?[^<\"" q "]+[\"" q "]?$" }
{
  print
  l = $0; sub(/\r$/, "", l)
  if (ouverts > 0) {                      # corps de heredoc : seule la ligne de fin compte
    if (tabs[1]) sub(/^\t+/, "", l)
    if (l == mots[1]) {
      for (i = 1; i < ouverts; i++) { mots[i] = mots[i + 1]; tabs[i] = tabs[i + 1] }
      ouverts--
    }
    next
  }
  n = split(l, m, " ")
  if (n == 0 || m[1] ~ /^#/) next         # ligne vide ou commentaire : état inchangé
  est_from = (!suite && toupper(m[1]) == "FROM")
  suite = (l ~ /\\[ \t]*$/)
  if (est_from) {
    if (suite) exit 3
    for (i = 2; i <= n && m[i] ~ /^--/; i++) ;
    if (m[i] != "scratch") insere()
    next
  }
  for (i = 1; i <= n; i++) if (m[i] ~ heredoc) {
    ouverts++
    tabs[ouverts] = (m[i] ~ /<<-/)
    sub(/^[0-9]*<<-?/, "", m[i]); gsub("[\"" q "]", "", m[i])
    mots[ouverts] = m[i]
  }
}
END { if (ouverts > 0) exit 4 }' "$source" > "$tmp/Dockerfile"
case $? in
  0) ;;
  3) refus "instruction FROM sur plusieurs lignes (\\ en fin de ligne) non gérée : $source" ;;
  4) refus "heredoc non fermé en fin de fichier (ou \`<<MOT\` pris à tort pour un heredoc), cas non géré : $source" ;;
  *) refus "réécriture impossible : $source" ;;
esac

docker buildx build -f "$tmp/Dockerfile" --build-context "cloud-session-ca=$tmp" "${args[@]}"
CLOUD_DOCKER_BUILD
  pose=$?   # ici et non sur la ligne d'ouverture : publier.sh y attend l'enveloppe en fin de ligne
  # Le rc compte aussi : une ancienne version exécutable survit à une réécriture en échec.
  { [ "$pose" -eq 0 ] && [ -x "$cible" ]; } || { echo "claude-cloud: $cible non posé" >&2; return 1; }
  [ "$(readlink "$lien")" = "$cible" ] || { mkdir -p "$CLOUD_BIN" && ln -sfn "$cible" "$lien"; }
  # Relu après coup : sur un dossier homonyme, ln crée le lien dedans et rend 0.
  [ "$(readlink "$lien")" = "$cible" ] || { echo "claude-cloud: lien $lien non posé" >&2; return 1; }
  # `|| rc=1` après l'ouverture : publier.sh ne passe pas ce corps (du Markdown) à bash -n.
  annoncer_bloc cloud-docker <<'CLOUD_DOCKER_BLOC' || rc=1
<!-- cloud-docker:début — bloc géré par le setup cloud (forge), réécrit à chaque construction -->
## Docker en session cloud

Les conteneurs sortent sans proxy, mais la sortie HTTPS est interceptée et ils ne connaissent
pas l'autorité de la session (`/root/.ccr/ca-bundle.crt`).

- Bâtir une image : `cloud-docker-build [options de docker buildx build] CONTEXTE`, jamais
  `docker build` nu. Ne jamais modifier un Dockerfile du projet pour cela, ni désactiver la
  vérification TLS, ni ajouter `--network host` ou des variables de proxy.
- `docker compose` : bâtir d'abord par `cloud-docker-build -t <image attendue par le compose>`,
  puis `docker compose up -d --no-build`.
- `docker run` qui doit sortir en HTTPS, image bâtie par l'outil comprise : ajouter
  `-v /root/.ccr/ca-bundle.crt:/cloud-session-ca.crt:ro`, puis `-e VAR=/cloud-session-ca.crt`
  pour `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE`, `NODE_EXTRA_CA_CERTS` et `CURL_CA_BUNDLE`.
- Une image bâtie ainsi contient l'autorité de la session : elle vaut pour une recette
  fonctionnelle, jamais pour une publication. Ne pas la pousser vers un registre ; écrire
  cette réserve dans tout verdict.
<!-- cloud-docker:fin -->
CLOUD_DOCKER_BLOC
  return "$rc"
}
main() {
  local etape rc=0
  : > "$JOURNAL"
  prerequis || return 1
  for etape in $CLOUD_ETAPES; do
    if ! declare -F "etape_$etape" > /dev/null; then
      echo "claude-cloud: étape inconnue : $etape" >&2
      rc=1
      continue
    fi
    echo "début $etape" >> "$JOURNAL"
    # stderr de l'étape aussi au journal ; stdout inchangé ; r = rc de l'étape, pas du tee.
    { "etape_$etape" 2>&1 1>&3 3>&- | tee -a "$JOURNAL" >&2; } 3>&1
    local r=${PIPESTATUS[0]}
    echo "fin $etape rc=$r" >> "$JOURNAL"
    [ "$r" -eq 0 ] || rc=1
  done
  return "$rc"
}

main "$@"
