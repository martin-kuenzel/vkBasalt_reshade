#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Fetches the ReShade shader repositories listed in sources_reshade.conf, merges
# them into build/shaders/Merged, blacklists the shaders that do not work and
# generates build/vkBasalt.conf.

SCRIPT_DIR="$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")"
HEAD_FILE="$SCRIPT_DIR/vkBasalt.conf.default.head"
SOURCES_FILE="$SCRIPT_DIR/sources_reshade.conf"
USER_BLACKLIST_FILE="$SCRIPT_DIR/shaders_blacklist.conf"
PARSER="$SCRIPT_DIR/lib/parse_uniforms.awk"
BUILD_DIR="$SCRIPT_DIR/build"
SHADERS_DIR="$BUILD_DIR/shaders"
CONF_FILE="$BUILD_DIR/vkBasalt.conf"
BLACKLIST_FILE="$BUILD_DIR/blacklist.txt"
SOURCES_LOG="$BUILD_DIR/sources.log"
STAGING="" # temporary directory inside BUILD_DIR, set by main

# Filled by read_sources; the three arrays share their indices.
SOURCE_URLS=()
SOURCE_REFS=()
SOURCE_DIRS=()

# Filled by read_user_blacklist, the keys are effect names (without ".fx").
declare -A USER_BLACKLIST=() # reason
declare -A USER_KEEP=()      # 1 for "!Name"

# Results of blacklist_listed and check_shaders, with the same keys.
declare -A BLACKLIST=() # reason
declare -A KEPT=()      # reason of the shaders that fail, but are in USER_KEEP
declare -A PASSED=()    # 1
CHECKED=0               # number of checked shaders, 0 if there was no check

log() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
	printf 'error: %s\n' "$*" >&2
	exit 1
}

usage() {
	cat <<-EOF
		Usage: ${0##*/} [-h|--help|--no-check]

		Fetches the shader repositories listed in sources_reshade.conf and generates
		build/shaders and build/vkBasalt.conf. Shaders that do not work are left out
		and listed in build/blacklist.txt.

		  --no-check  do not check whether the shaders work, only leave out the ones
		              listed in shaders_blacklist.conf

		The check needs vkbasalt-shader-check, which is part of
		https://github.com/martin-kuenzel/vkBasalt. It is searched in PATH and
		~/.local/bin, or set VKBASALT_SHADER_CHECK to its path.

		Exit codes: 0 success, 1 error (an existing build is kept), 2 wrong usage,
		3 build installed, but at least one source could not be fetched.
	EOF
}

# Removes the staging directory. If the swap in install_build was interrupted
# (staged conf not moved yet), the previous files are put back first.
cleanup() {
	[[ -n $STAGING ]] || return 0
	if [[ -d $STAGING/old && -e $STAGING/vkBasalt.conf ]]; then
		[[ -e $STAGING/shaders ]] || rm -rf -- "$SHADERS_DIR"
		[[ ! -e $STAGING/old/shaders ]] || mv -T -- "$STAGING/old/shaders" "$SHADERS_DIR"
		[[ -e $STAGING/blacklist.txt ]] || rm -f -- "$BLACKLIST_FILE"
		[[ ! -e $STAGING/old/blacklist.txt ]] || mv -fT -- "$STAGING/old/blacklist.txt" "$BLACKLIST_FILE"
	fi
	rm -rf -- "$STAGING"
}

check_requirements() {
	local tool
	for tool in git awk; do
		command -v "$tool" >/dev/null || die "could not find $tool"
	done
	[[ -r $SOURCES_FILE ]] || die "cannot read $SOURCES_FILE"
	[[ -r $PARSER ]] || die "cannot read $PARSER"
	# vkBasalt.conf has no way to escape these inside a quoted value.
	[[ $SCRIPT_DIR != *[\"$'\n']* ]] || die "the path $SCRIPT_DIR must not contain quotes or newlines"
}

# trim TEXT: sets REPLY to TEXT without surrounding blanks.
trim() {
	REPLY="${1#"${1%%[![:space:]]*}"}"
	REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
}

# clean_text TEXT: sets REPLY to TEXT as a single short line of printable ASCII.
# For untrusted text which gets into the terminal or a file.
clean_text() {
	trim "${1//[^ -~]/}"
	((${#REPLY} <= 300)) || REPLY="${REPLY:0:297}..."
}

# Parses SOURCES_FILE. All invalid lines are reported before giving up.
read_sources() {
	local line url ref extra name dir problem n lineno=0 invalid=0
	local -A used=([Merged]=1)

	while IFS= read -r line || [[ -n $line ]]; do
		lineno=$((lineno + 1))
		line="${line%$'\r'}"
		[[ $line != '#'* ]] || continue
		read -r url ref extra <<<"${line%%[[:space:]]#*}"
		[[ -n $url ]] || continue

		name="${url%/}"
		name="${name%.git}"
		name="${name##*/}"
		name="${name//[^A-Za-z0-9_.+-]/_}"

		problem=""
		if [[ $url != https://?* ]]; then
			problem="only https:// URLs are accepted"
		elif [[ -z $name || $name == . || $name == .. ]]; then
			problem="cannot derive a repository name from the URL"
		elif [[ -n $extra ]]; then
			problem="expected: URL [REF]"
		elif [[ -n $ref ]] && { [[ $ref == -* ]] || ! git check-ref-format --allow-onelevel "$ref"; }; then
			problem="invalid ref"
		fi
		if [[ -n $problem ]]; then
			printf 'error: %s line %d: %s: %s\n' "${SOURCES_FILE##*/}" "$lineno" "$problem" "$line" >&2
			invalid=1
			continue
		fi

		# A prefix, as the name's ending matters to merge_files ("*haders/").
		dir="$name"
		for ((n = 2; ${used[$dir]:-0}; n++)); do dir="${n}_$name"; done
		used[$dir]=1

		SOURCE_URLS+=("$url")
		SOURCE_REFS+=("$ref")
		SOURCE_DIRS+=("$dir")
	done <"$SOURCES_FILE"

	((!invalid)) || die "nothing was changed"
	((${#SOURCE_URLS[@]})) || die "no sources in $SOURCES_FILE"
}

# Whether NAME can be used for an effect in vkBasalt.conf and in the blacklists.
is_effect_name() {
	[[ $1 =~ ^[A-Za-z0-9_+-]([A-Za-z0-9_.+\ -]*[A-Za-z0-9_.+-])?$ ]] && ! is_vkbasalt_option "$1"
}

# Parses USER_BLACKLIST_FILE, which is optional: "Name [# reason]" or "!Name".
# The last line for a name wins.
read_user_blacklist() {
	local line name reason keep lineno=0
	[[ -e $USER_BLACKLIST_FILE ]] || return 0

	while IFS= read -r line || [[ -n $line ]]; do
		lineno=$((lineno + 1))
		trim "$line"
		line="$REPLY"
		[[ -n $line && $line != '#'* ]] || continue

		reason=""
		[[ $line != *[[:space:]]'#'* ]] || reason="${line#*[[:space:]]#}"
		clean_text "$reason"
		reason="${REPLY:-listed in ${USER_BLACKLIST_FILE##*/}}"

		name="${line%%[[:space:]]#*}"
		keep=""
		[[ $name != '!'* ]] || keep=1
		trim "${name#!}"
		name="${REPLY%.fx}"
		if ! is_effect_name "$name"; then
			warn "${USER_BLACKLIST_FILE##*/} line $lineno: ignoring invalid name ${name@Q}"
			continue
		fi
		USER_KEEP[$name]="$keep"
		USER_BLACKLIST[$name]="${keep:-$reason}"
	done <"$USER_BLACKLIST_FILE"
}

# fetch_source URL REF DIR: shallow checkout of REF (default branch if empty).
# Called in a condition, where "set -e" has no effect, hence the && chain.
fetch_source() {
	local url="$1" ref="${2:-HEAD}" dir="$3"
	git init -q -- "$dir" &&
		git -C "$dir" remote add -- origin "$url" &&
		git -C "$dir" fetch -q --depth 1 -- origin "$ref" &&
		git -C "$dir" checkout -q --detach FETCH_HEAD -- &&
		log "fetched $url${2:+ ($2)} at $(git -C "$dir" rev-parse HEAD) into ${dir##*/}"
}

# Fetches all sources and drops those that failed from SOURCE_DIRS.
fetch_sources() {
	local i dir
	for i in "${!SOURCE_URLS[@]}"; do
		dir="$STAGING/shaders/${SOURCE_DIRS[i]}"
		if ! fetch_source "${SOURCE_URLS[i]}" "${SOURCE_REFS[i]}" "$dir"; then
			warn "could not fetch ${SOURCE_URLS[i]}${SOURCE_REFS[i]:+ (${SOURCE_REFS[i]})}, skipping it"
			rm -rf -- "$dir"
			unset "SOURCE_DIRS[i]"
		fi
	done
	((${#SOURCE_DIRS[@]})) || die "no source could be fetched"
}

# merge_files PATTERN SUBDIR: links all files matching PATTERN into
# Merged/SUBDIR. The first file of a name wins, in the order of the sources.
merge_files() {
	local pattern="$1" merged="$STAGING/shaders/Merged/$2" list="$STAGING/files" dir path name
	local -A origin=()
	mkdir -p -- "$merged"
	for dir in "${SOURCE_DIRS[@]}"; do
		# Relative paths, so that PATTERN cannot match a parent of build/.
		(cd -- "$STAGING/shaders" && find "./$dir" -name .git -prune -o -type f -path "$pattern" -print0) |
			LC_ALL=C sort -z >"$list"
		while IFS= read -r -d '' path; do
			path="${path#./}"
			name="${path##*/}"
			if [[ -e $merged/$name ]]; then
				warn "duplicate file: using ${origin[$name]@Q}, ignoring ${path@Q}"
				continue
			fi
			origin[$name]="$path"
			ln -s -- "../../$path" "$merged/$name"
		done <"$list"
	done
}

# Removes the effects with unusable names. vkBasalt would find them on its own.
drop_unusable_names() {
	local file name
	find "$STAGING/shaders/Merged/Shaders" -name '*.fx' -print0 | sort -z >"$STAGING/files"
	while IFS= read -r -d '' file; do
		name="${file##*/}"
		name="${name%.fx}"
		if ! is_effect_name "$name"; then
			warn "effect name ${name@Q} cannot be used in vkBasalt.conf, skipping it"
			rm -- "$file"
		fi
	done <"$STAGING/files"
}

has_effects() { [[ -n $(find "$STAGING/shaders/Merged/Shaders" -name '*.fx' -print -quit) ]]; }

# blacklist NAME REASON. The link has to go, as vkBasalt offers every .fx file
# in reshadeIncludePath in its overlay.
blacklist() {
	BLACKLIST[$1]="$2"
	rm -- "$STAGING/shaders/Merged/Shaders/$1.fx"
}

# Applies USER_BLACKLIST.
blacklist_listed() {
	local name
	while IFS= read -r name; do
		[[ -n $name ]] || continue
		if [[ ! -e $STAGING/shaders/Merged/Shaders/$name.fx ]]; then
			warn "${USER_BLACKLIST_FILE##*/}: there is no shader ${name@Q}"
		elif [[ -z ${USER_KEEP[$name]} ]]; then
			blacklist "$name" "${USER_BLACKLIST[$name]}"
		fi
	done < <(printf '%s\n' "${!USER_BLACKLIST[@]}" | sort)
}

# included_effects NAME...: prints those which a merged file includes. This may
# print too many (e.g. for an include in "#if 0"), but does not miss any.
included_effects() {
	local includes name
	includes="$(cat -- "$STAGING"/shaders/Merged/Shaders/* | tr -d '\0' | grep -aE '#[[:space:]]*include' || true)"
	for name in "$@"; do
		[[ $includes != *[\"\<\\/]"$name.fx"[\"\>]* ]] || printf '%s\n' "$name"
	done
}

# Prints the path of vkbasalt-shader-check, fails if there is none.
find_checker() {
	if [[ -n ${VKBASALT_SHADER_CHECK:-} ]]; then
		command -v -- "$VKBASALT_SHADER_CHECK"
	else
		command -v vkbasalt-shader-check || command -v -- "${HOME:-}/.local/bin/vkbasalt-shader-check"
	fi
}

# run_checker CHECKER: checks all merged effects and sets FAILED (name to reason)
# and PASSED. Fails without changing them if the result is not usable.
run_checker() {
	local checker="$1" merged="$STAGING/shaders/Merged" out="$STAGING/check" status=0 i=0 line file name
	local -a files=("$merged"/Shaders/*.fx)
	local -A passed=() failed=()

	"$checker" --include-path "$merged/Shaders" --texture-path "$merged/Textures" "${files[@]}" \
		</dev/null >"$out" 2>"$out.err" || status=$?
	while IFS= read -r line; do
		clean_text "$line"
		[[ -z $REPLY ]] || printf '%s: %s\n' "${checker##*/}" "$REPLY" >&2
	done < <(head -n 20 -- "$out.err")
	if ((status)); then
		warn "the check of the shaders failed (exit code $status)"
		return 1
	fi

	# One line per file in the same order. Anything else is not trusted.
	while IFS= read -r line; do
		file="${files[i]:-}"
		name="${file##*/}"
		name="${name%.fx}"
		if [[ -n $file && $line == "$file"$'\tok'?($'\t'*) ]]; then
			passed[$name]=1
		elif [[ -n $file && $line == "$file"$'\tfailed\t'* ]]; then
			line="${line#"$file"$'\tfailed\t'}"
			# The staging directory has a random name and is gone afterwards.
			line="${line//"$merged/Shaders/"/}"
			clean_text "${line//"$STAGING/"/}"
			failed[$name]="${REPLY:-unknown reason}"
		else
			i=-1
			break
		fi
		i=$((i + 1))
	done <"$out"
	if ((i != ${#files[@]})); then
		warn "the check of the shaders gave an incomplete or invalid result"
		return 1
	fi

	PASSED=()
	for name in "${!passed[@]}"; do PASSED[$name]=1; done
	FAILED=()
	for name in "${!failed[@]}"; do FAILED[$name]="${failed[$name]}"; done
}

# Blacklists all shaders that do not work, except for the ones in USER_KEEP.
check_shaders() {
	local checker name included total
	local -a new
	local -A FAILED=()

	if ! checker="$(find_checker)"; then
		warn "the shaders were NOT checked, some of them may not work: ${VKBASALT_SHADER_CHECK:-vkbasalt-shader-check} was not found." \
			"It is installed with https://github.com/martin-kuenzel/vkBasalt, see \"Broken shaders\" in README.md"
		return 0
	fi

	total="$(printf '%s\n' "$STAGING"/shaders/Merged/Shaders/*.fx | wc -l)"
	log "checking $total shaders, this may take a few minutes ..."
	while run_checker "$checker"; do
		CHECKED="$total"
		new=()
		KEPT=()
		for name in "${!FAILED[@]}"; do
			if [[ -n ${USER_KEEP[$name]:-} ]]; then
				KEPT[$name]="${FAILED[$name]}"
			else
				blacklist "$name" "${FAILED[$name]}"
				new+=("$name")
			fi
		done
		has_effects || return 0

		# Shaders that include a blacklisted one do not work any more.
		included="$(included_effects "${new[@]}" | sort | paste -sd ' ')"
		[[ -n $included ]] || return 0
		log "checking again, as other shaders may include the blacklisted: $included"
	done
	if ((CHECKED)); then
		warn "using the first result, but shaders that include $included may not work"
	else
		warn "the shaders were NOT checked, some of them may not work"
	fi
}

# Without a check, nothing else finds the shaders that include a blacklisted one.
warn_unchecked_includes() {
	local name
	while IFS= read -r name; do
		[[ -z $name ]] || warn "$name is blacklisted, but other shaders may include it and not work without it"
	done < <(included_effects "${!BLACKLIST[@]}" | sort)
}

# print_reasons ARRAY FORMAT: prints the entries of the associative array ARRAY,
# sorted by name. FORMAT gets the name and the reason.
print_reasons() {
	local -n reasons="$1"
	local name
	while IFS= read -r name; do
		# shellcheck disable=SC2059
		[[ -z $name ]] || printf "$2" "$name" "${reasons[$name]}"
	done < <(printf '%s\n' "${!reasons[@]}" | sort)
}

print_blacklist() {
	cat <<-'EOF'
		# Generated by run.sh, changes are lost on the next run: shaders that are left
		# out of the build, with the reason after a tab. Use shaders_blacklist.conf to
		# add shaders or to keep them.
	EOF
	print_reasons BLACKLIST '%s\t%s\n'
}

# Prints the active settings of the head file, the key and the value each on a
# line of its own. Read like vkBasalt does it: "#" starts a comment and blanks
# are dropped, both only outside of quotes.
head_settings() {
	[[ -e $HEAD_FILE ]] || return 0
	awk '{
		key = value = ""; quoted = equals = 0
		for (i = 1; i <= length($0); i++) {
			c = substr($0, i, 1)
			if (c == "\"") { quoted = !quoted; continue }
			if (!quoted) {
				if (c == "#") break
				if (c == " " || c == "\t") continue
				if (c == "=") { equals = 1; continue }
			}
			if (equals) value = value c; else key = key c
		}
		if (key != "" && value != "") print key "\n" value
	}' "$HEAD_FILE"
}

is_vkbasalt_option() {
	case "$1" in
	effects | disabledEffects | reshadeTexturePath | reshadeIncludePath | toggleKey | overlayKey | overlayBlockInput | enableOnLaunch | depthCapture | lutFile) ;;
	cas[A-Z]* | dls[A-Z]* | fxaa[A-Z]* | smaa[A-Z]* | deband[A-Z]*) ;;
	*) return 1 ;;
	esac
}

# Prints the config for all merged effects. See the generated comment below for
# why some of the parameters are commented out.
print_conf() {
	local file name key type value reason output enabled=""
	local -a effects=() names=() missing=()
	local -A params=() is_effect=() in_head=() first=() conflict=() unlisted=() seen

	output="$(head_settings)"
	while IFS= read -r key && IFS= read -r value; do
		in_head[$key]=1
		[[ $key != effects ]] || enabled="$value" # the last one wins
	done <<<"$output"

	# First pass: collect effects and parameters to find the ambiguous names.
	for file in "$STAGING"/shaders/Merged/Shaders/*.fx; do
		name="${file##*/}"
		name="${name%.fx}"
		effects+=("$name")
		is_effect[$name]=1
		output="$(awk -v all=1 -f "$PARSER" "$file")"
		while IFS=$'\t' read -r key type value; do
			[[ -n $key ]] || continue
			# Shaders are untrusted: nothing else may get into the config.
			if [[ ! $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ || ! $value =~ ^[A-Za-z0-9_.+-]*$ ]]; then
				warn "$name.fx: ignoring unusable parameter ${key@Q} = ${value@Q}"
				continue
			fi
			if [[ -z $value ]]; then # vector or other default that cannot be listed
				unlisted[$key]=1
				continue
			fi
			params[$name]+="$key $value"$'\n'
			[[ ${first[$key]:=$type $value} == "$type $value" ]] || conflict[$key]=1
		done <<<"$output"
	done

	# vkBasalt would only fail to load a missing effect when the game starts.
	[[ -z $enabled ]] || IFS=: read -ra names <<<"$enabled"
	for name in "${names[@]}"; do
		case "$name" in
		cas | dls | fxaa | smaa | deband | lut) continue ;; # built into vkBasalt
		esac
		# Blacklisted ones are no reason to stop, warn_used_effects tells about them.
		[[ -z $name || -z ${BLACKLIST[$name]:-} ]] || continue
		# An empty name is no valid subscript, but vkBasalt looks it up as well.
		[[ -n $name && -n ${is_effect[$name]:-}${in_head[$name]:-} ]] || missing+=("${name@Q}")
	done
	((!${#missing[@]})) || die "\"effects\" in ${HEAD_FILE##*/} contains unknown effects: ${missing[*]}"

	[[ ! -e $HEAD_FILE ]] || cat -- "$HEAD_FILE"
	cat <<-'EOF'


		# ---------------------------------------------------------------------------
		# Generated by run.sh: all effects found, each with the default values of its
		# parameters. Changes are lost on the next run, also the ones that are saved in
		# the overlay of vkBasalt. Use a copy of this file to keep them.
		#
		# All effects can be turned on in the overlay (END key, "More effects") while
		# the game is running, "Save" there remembers them. You can also add their names
		# to "effects" at the top (separated by ":").
		#
		# vkBasalt keeps all keys in one global list in which the last value wins. A
		# parameter therefore applies to every effect that has one of this name. It is
		# commented out below if setting it would do harm, that is if its name
		#   - is also the name of an effect (it would replace the path of the effect),
		#   - has different defaults in different shaders, or is a vector or
		#     has a computed default in one of them, or
		#   - is an option of vkBasalt itself or is set above.
		# The effects then use their own defaults. You can uncomment such a parameter
		# (except the name of an effect), but only once, as it applies to all of them.
		# ---------------------------------------------------------------------------
	EOF
	if ((${#BLACKLIST[@]})); then
		printf '\n# Blacklisted, not available:\n'
		print_reasons BLACKLIST '#   %s: %s\n'
	fi

	for name in "${effects[@]}"; do
		key="$name"
		[[ $key != *' '* ]] || key="\"$key\""
		printf '\n#%s.fx\n\n%s = "%s"\n\n' "$name" "$key" "$SHADERS_DIR/Merged/Shaders/$name.fx"
		seen=()
		while read -r key value; do
			[[ -n $key && -z ${seen["$key $value"]:-} ]] || continue
			seen["$key $value"]=1
			reason=""
			if [[ -n ${is_effect[$key]:-} ]]; then
				reason="name of an effect"
			elif is_vkbasalt_option "$key"; then
				reason="option of vkBasalt"
			elif [[ -n ${in_head[$key]:-} ]]; then
				reason="already set above"
			elif [[ -n ${conflict[$key]:-} ]]; then
				reason="default differs between shaders"
			elif [[ -n ${unlisted[$key]:-} ]]; then
				reason="vector or computed default in another shader"
			fi
			printf '%s%s = %s%s\n' "${reason:+#}" "$key" "$value" "${reason:+ # $reason}"
		done <<<"${params[$name]:-}"
	done

	printf '\nreshadeTexturePath = "%s"\n' "$SHADERS_DIR/Merged/Textures"
	printf 'reshadeIncludePath = "%s"\n' "$SHADERS_DIR/Merged/Shaders"
}

# Swaps the finished build in. Only renames inside BUILD_DIR, the conf comes
# last; cleanup rolls back if this does not get to the end.
install_build() {
	mkdir -- "$STAGING/old"
	[[ ! -e $SHADERS_DIR ]] || mv -T -- "$SHADERS_DIR" "$STAGING/old/shaders"
	[[ ! -e $BLACKLIST_FILE ]] || mv -T -- "$BLACKLIST_FILE" "$STAGING/old/blacklist.txt"
	mv -T -- "$STAGING/shaders" "$SHADERS_DIR"
	mv -T -- "$STAGING/blacklist.txt" "$BLACKLIST_FILE"
	mv -fT -- "$STAGING/vkBasalt.conf" "$CONF_FILE"
}

# Prints what changed since the blacklist of the previous build, if there is one.
report_changes() {
	local name list
	local -a new=() works=() unknown=()
	local -A old=()
	[[ -e $STAGING/old/blacklist.txt ]] || return 0

	while IFS=$'\t' read -r name _; do
		if is_effect_name "$name"; then old[$name]=1; fi
	done <"$STAGING/old/blacklist.txt"
	for name in "${!BLACKLIST[@]}"; do
		[[ -n ${old[$name]:-} ]] || new+=("$name")
	done
	for name in "${!old[@]}"; do
		if [[ -n ${BLACKLIST[$name]:-} || ! -e $SHADERS_DIR/Merged/Shaders/$name.fx ]]; then
			continue # still blacklisted or not in the sources any more
		elif [[ -n ${PASSED[$name]:-} ]]; then
			works+=("$name")
		else
			unknown+=("$name")
		fi
	done
	for list in "newly blacklisted:new" "works again:works" "no longer blacklisted, but not known to work:unknown"; do
		local -n changed="${list##*:}"
		((${#changed[@]} == 0)) || log "${list%:*}: $(printf '%s\n' "${changed[@]}" | sort | paste -sd , | sed 's/,/, /g')"
	done
}

# Warns about blacklisted effects which the head file uses.
warn_used_effects() {
	local key value output name
	local -A options=()
	local -a used
	output="$(head_settings)"
	while IFS= read -r key && IFS= read -r value; do
		options[$key]="$value" # the last one wins
	done <<<"$output"
	for key in effects disabledEffects; do
		IFS=: read -ra used <<<"${options[$key]:-}"
		for name in "${used[@]}"; do
			case "$name" in
			'' | cas | deband | dls | fxaa | lut | smaa) continue ;; # built into vkBasalt
			esac
			# An option with this name is the path of another shader.
			[[ -n ${BLACKLIST[$name]:-} && -z ${options[$name]:-} ]] || continue
			warn "$name is in \"$key\" of ${HEAD_FILE##*/}, but is blacklisted and will not work: ${BLACKLIST[$name]}"
		done
	done
}

# Tells the user about the result of the check and the blacklist.
report_shaders() {
	local automatic=0 name summary
	for name in "${!BLACKLIST[@]}"; do
		[[ -n ${USER_BLACKLIST[$name]:-} ]] || automatic=$((automatic + 1))
	done
	if ((CHECKED)); then
		summary="checked $CHECKED shaders: ${#PASSED[@]} work, $automatic blacklisted"
		((${#KEPT[@]} == 0)) || summary+=", ${#KEPT[@]} kept although not working"
	else
		summary="the shaders were not checked"
	fi
	name=$((${#BLACKLIST[@]} - automatic))
	((name == 0)) || summary+=", $name blacklisted by ${USER_BLACKLIST_FILE##*/}"
	log "$summary"
	print_reasons BLACKLIST '  %s: %s\n'
	print_reasons KEPT '  %s (kept): %s\n'
	report_changes
	log "blacklist: $BLACKLIST_FILE"
	warn_used_effects
}

# Appends the commits of the installed build to SOURCES_LOG, in the format of
# SOURCES_FILE. Never overwrites: the last good state may be an older one.
# Called in a condition like fetch_source. Written at once, to not leave half a
# block behind if a commit cannot be read.
log_sources() {
	local i sha block
	block="# $(date -u '+%Y-%m-%d %H:%M:%S') UTC" || return
	((${#SOURCE_DIRS[@]} == ${#SOURCE_URLS[@]})) || block+=", incomplete: some sources could not be fetched"
	for i in "${!SOURCE_DIRS[@]}"; do
		sha="$(git -C "$SHADERS_DIR/${SOURCE_DIRS[i]}" rev-parse HEAD)" || return
		block+=$'\n'"${SOURCE_URLS[i]} $sha"
	done
	printf '%s\n' "$block" >>"$SOURCES_LOG"
}

main() {
	local check=1
	set -euo pipefail
	export LC_ALL=C # deterministic order and ASCII-only character ranges

	case "$#:${1:-}" in
	0:) ;;
	1:--no-check) check=0 ;;
	1:-h | 1:--help)
		usage
		return 0
		;;
	*)
		usage >&2
		return 2
		;;
	esac

	# Applies to redirects, too. Can be overridden, e.g. by users whose git config
	# rewrites https:// URLs to ssh (GIT_ALLOW_PROTOCOL=https:ssh).
	export GIT_ALLOW_PROTOCOL="${GIT_ALLOW_PROTOCOL:-https}"
	# Never ask for credentials, neither in the terminal nor in a dialog.
	export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true
	# Give up on a transfer that is stalled (below 1 byte/s) for 60 seconds. A slow
	# one goes on. Does not cover a hang while the TLS connection is being set up.
	export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1}"
	export GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-60}"

	check_requirements
	read_sources
	read_user_blacklist

	trap cleanup EXIT
	mkdir -p -- "$BUILD_DIR"
	STAGING="$(mktemp -d -- "$BUILD_DIR/.staging.XXXXXX")"
	mkdir -- "$STAGING/shaders"

	fetch_sources
	merge_files '*/*haders/*.fx*' Shaders
	merge_files '*/*extures/*.*' Textures
	drop_unusable_names
	has_effects || die "the sources contain no effects"
	blacklist_listed
	if ((check)) && has_effects; then check_shaders; fi
	if ! has_effects; then
		print_reasons BLACKLIST '  %s: %s\n' >&2
		die "all shaders are blacklisted"
	fi
	((CHECKED)) || warn_unchecked_includes
	print_blacklist >"$STAGING/blacklist.txt"
	print_conf >"$STAGING/vkBasalt.conf"
	install_build

	log "created $CONF_FILE"
	report_shaders
	# The new build is in place and usable, so this is not an error.
	log_sources || warn "could not record the commits of this build in $SOURCES_LOG"
	if ((${#SOURCE_DIRS[@]} < ${#SOURCE_URLS[@]})); then
		warn "the build is incomplete, some sources could not be fetched"
		return 3
	fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	main "$@"
fi
