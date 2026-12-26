#!/usr/bin/env bats
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Offline tests for run.sh. The https:// URLs of the sources are redirected to
# local git repositories by a git config made for the test.

# "run --separate-stderr" sets $stderr:
# shellcheck disable=SC2154
bats_require_minimum_version 1.5.0

setup() {
	local root="$BATS_TEST_DIRNAME/.."
	REPOS="$BATS_TEST_TMPDIR/repos"
	PROJECT="$BATS_TEST_TMPDIR/my project"
	CONF="$PROJECT/build/vkBasalt.conf"
	MERGED="$PROJECT/build/shaders/Merged"
	BLACKLIST="$PROJECT/build/blacklist.txt"
	BIN="$BATS_TEST_TMPDIR/tools"

	mkdir -p "$REPOS" "$PROJECT/build"
	cp -r "$root/run.sh" "$root/lib" "$PROJECT/"
	printf 'effects = dls\ndlsSharpness = 0.5\n#Commented = 1\n' >"$PROJECT/vkBasalt.conf.default.head"

	export GIT_CONFIG_NOSYSTEM=1
	export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig"
	export GIT_ALLOW_PROTOCOL="file:https"
	git config --global url."file://$REPOS/".insteadOf "https://example.test/"
	git config --global user.name test
	git config --global user.email test@example.test
	git config --global init.defaultBranch main

	# No test may find a real vkbasalt-shader-check.
	export HOME="$BATS_TEST_TMPDIR/home"
	export VKBASALT_SHADER_CHECK="$BIN/fake-check"
	export FAKE="$BATS_TEST_TMPDIR/fake"
	mkdir -p "$HOME" "$BIN" "$FAKE"
	fake_checker 'result "$@"'
}

# fake_checker COMMANDS: replaces the checker. "result FILE..." prints the usual
# output: a shader fails if $FAKE/NAME exists, which contains the reason, or if it
# includes a file that does not exist.
fake_checker() {
	cat >"$BIN/fake-check" <<-'EOF'
		#!/bin/bash
		result() {
			local file name missing
			for file in "$@"; do
				name="${file##*/}"
				name="${name%.fx}"
				missing="$(sed -n 's/^#include "\(.*\)"$/\1/p' "$file")"
				if [[ -e $FAKE/$name ]]; then
					printf '%s\tfailed\t%s\n' "$file" "$(<"$FAKE/$name")"
				elif [[ -n $missing && ! -e ${file%/*}/$missing ]]; then
					printf '%s\tfailed\tmissing include %s\n' "$file" "$missing"
				else
					printf '%s\tok\t\n' "$file"
				fi
			done
		}
		echo run >>"$FAKE.log"
		[[ $1 == --include-path && -d $2 && $3 == --texture-path && -d $4 ]] || exit 2
		shift 4
		(($#)) || exit 2
	EOF
	printf '%s\n' "$1" >>"$BIN/fake-check"
	chmod +x "$BIN/fake-check"
}

# fails NAME [REASON], works NAME: sets the result of the fake checker.
fails() { printf '%s' "${2-does not compile}" >"$FAKE/$1"; }
works() { rm "$FAKE/$1"; }

# shaders NAME...: one repository with these shaders as only source.
shaders() {
	local name
	for name in "$@"; do add_file repo "Shaders/$name.fx" "$(uniform "p$name" 1)"; done
	sources https://example.test/repo
}

user_blacklist() { printf "$1" >"$PROJECT/shaders_blacklist.conf"; }

# The entries of blacklist.txt without its header.
blacklisted() { grep -v '^#' "$BLACKLIST"; }

# add_file REPO PATH [CONTENT]: commits a file, creates the repository if needed.
add_file() {
	local dir="$REPOS/$1"
	[[ -d $dir ]] || git init -q "$dir"
	mkdir -p "$(dirname "$dir/$2")"
	printf '%s\n' "${3:-}" >"$dir/$2"
	git -C "$dir" add -A
	git -C "$dir" commit -qm "add $2"
}

# uniform NAME VALUE [TYPE]
uniform() { printf 'uniform %s %s < ui_type = "drag"; > = %s;\n' "${3:-float}" "$1" "$2"; }

sources() { printf '%s\n' "$@" >"$PROJECT/sources_reshade.conf"; }

build() { run --separate-stderr "$PROJECT/run.sh" "$@"; }

has_line() { grep -qxF -- "$1" "$CONF" || { echo "missing: $1"; cat "$CONF"; return 1; }; }
no_match() { ! grep -E -- "$1" "$CONF"; }

# Prints the names in a directory on one line.
names() { (cd "$1" && printf "%s " *); }

no_staging() { [ -z "$(find "$PROJECT/build" -maxdepth 1 -name '.staging*')" ]; }

# Makes a build and remembers its state for assert_old_build.
old_build() {
	add_file good Shaders/Old.fx "$(uniform Foo 0.5)"
	sources https://example.test/good
	"$PROJECT/run.sh"
	cp "$CONF" "$BATS_TEST_TMPDIR/old.conf"
	echo $'Before\told' >>"$BLACKLIST"
	cp "$BLACKLIST" "$BATS_TEST_TMPDIR/old.txt"
	cp "$PROJECT/build/sources.log" "$BATS_TEST_TMPDIR/old.log"
}
assert_old_build() {
	cmp "$CONF" "$BATS_TEST_TMPDIR/old.conf"
	cmp "$BLACKLIST" "$BATS_TEST_TMPDIR/old.txt"
	cmp "$PROJECT/build/sources.log" "$BATS_TEST_TMPDIR/old.log"
	grep -q Foo "$MERGED/Shaders/Old.fx"
	no_staging
}

@test "-h and --help print the usage to stdout" {
	for option in -h --help; do
		build "$option"
		[ "$status" -eq 0 ]
		[[ $output == Usage:* ]]
		[ -z "$stderr" ]
	done
}

@test "unknown arguments print the usage to stderr and exit 2" {
	for args in --foo extra "" "-h -h"; do
		# shellcheck disable=SC2086
		if [[ -n $args ]]; then build $args; else build ""; fi
		[ "$status" -eq 2 ]
		[ -z "$output" ]
		[[ $stderr == Usage:* ]]
	done
}

@test "sourcing the script runs nothing" {
	run bash -c 'source "$1"; declare -F main; [[ $- != *e* ]]' _ "$PROJECT/run.sh"
	[ "$status" -eq 0 ]
	[ "$output" = main ]
}

@test "first build in a path with a space" {
	add_file repo Shaders/Sub/A.fx "$(uniform Foo 0.5)"
	add_file repo Shaders/A.fxh
	add_file repo Shaders/readme.txt
	add_file repo Textures/a.png
	add_file repo Other/B.fx
	sources https://example.test/repo
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[[ $output == *"$(git -C "$REPOS/repo" rev-parse HEAD)"* ]]
	[ "$(ls "$MERGED/Shaders")" = "$(printf 'A.fx\nA.fxh')" ]
	[ "$(ls "$MERGED/Textures")" = a.png ]
	[ "$(readlink "$MERGED/Shaders/A.fx")" = ../../repo/Shaders/Sub/A.fx ]
	[ -s "$MERGED/Shaders/A.fx" ]
	has_line 'effects = dls'
	has_line '#A.fx'
	has_line "A = \"$MERGED/Shaders/A.fx\""
	has_line 'Foo = 0.5'
	has_line "reshadeTexturePath = \"$MERGED/Textures\""
	has_line "reshadeIncludePath = \"$MERGED/Shaders\""
	no_match staging
	no_staging
}

@test "a missing head file and one without trailing newline work" {
	add_file repo Shaders/A.fx
	sources https://example.test/repo
	printf 'effects = A' >"$PROJECT/vkBasalt.conf.default.head"
	build
	[ "$status" -eq 0 ]
	has_line 'effects = A'
	rm "$PROJECT/vkBasalt.conf.default.head"
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
}

@test "a rebuild replaces the shaders but nothing else in build/" {
	old_build
	mkdir "$PROJECT/build/mine"
	touch "$PROJECT/build/mine/file" "$PROJECT/build/.gitkeep"
	add_file new Shaders/New.fx
	sources https://example.test/new
	build
	[ "$status" -eq 0 ]
	[ ! -e "$MERGED/Shaders/Old.fx" ]
	[ -e "$MERGED/Shaders/New.fx" ]
	[ ! -e "$PROJECT/build/shaders/good" ]
	[ -e "$PROJECT/build/mine/file" ]
	[ -e "$PROJECT/build/.gitkeep" ]
	no_staging
}

@test "the output is the same for every run" {
	for name in b a C _d; do add_file repo "Shaders/$name.fx" "$(uniform "p_$name" 1)"; done
	sources https://example.test/repo
	build
	cp "$CONF" "$BATS_TEST_TMPDIR/first"
	build
	cmp "$CONF" "$BATS_TEST_TMPDIR/first"
	[ "$(grep -o '^#.*\.fx$' "$CONF" | tr -d '\n')" = '#C.fx#_d.fx#a.fx#b.fx' ]
}

@test "sources: comments, blank lines, CRLF and a missing trailing newline" {
	add_file one Shaders/One.fx
	add_file two Shaders/Two.fx
	add_file three Shaders/Three.fx
	printf '# c\r\n\r\n   \n  # c\nhttps://example.test/one\r\n https://example.test/two main # c\r\nhttps://example.test/three' \
		>"$PROJECT/sources_reshade.conf"
	build
	[ "$status" -eq 0 ]
	[ "$(names "$MERGED/Shaders")" = 'One.fx Three.fx Two.fx ' ]
}

@test "sources: ref as branch, tag, annotated tag and SHA" {
	add_file repo Shaders/First.fx
	local sha
	sha="$(git -C "$REPOS/repo" rev-parse HEAD)"
	git -C "$REPOS/repo" tag v1
	git -C "$REPOS/repo" tag -a -m x v1a
	git -C "$REPOS/repo" branch feature/x
	add_file repo Shaders/Second.fx
	for ref in v1 v1a feature/x "$sha"; do
		sources "https://example.test/repo $ref"
		build
		[ "$status" -eq 0 ]
		[[ $output == *"$sha"* ]]
		[ "$(ls "$MERGED/Shaders")" = First.fx ]
		[ "$(git -C "$PROJECT/build/shaders/repo" rev-list --count HEAD)" -eq 1 ]
	done
}

@test "sources: a clone is shallow" {
	add_file repo Shaders/A.fx
	add_file repo Shaders/B.fx
	sources https://example.test/repo
	build
	[ "$(git -C "$PROJECT/build/shaders/repo" rev-list --count HEAD)" -eq 1 ]
}

@test "sources: an invalid line is an error before anything is fetched" {
	old_build
	for line in http://example.test/good "file://$REPOS/good" git@example.test:good ../good \
		'--upload-pack=x' 'ext::sh -c x' https:// https://example.test/.. \
		'https://example.test/good --upload-pack=x' 'https://example.test/good a:b' \
		'https://example.test/good main extra'; do
		sources https://example.test/good "$line"
		build
		echo "$line: $status $stderr"
		[ "$status" -eq 1 ]
		[[ $stderr == *"line 2"*"$line"* ]]
		[[ $output != *fetched* ]]
		assert_old_build
	done
}

@test "only https is allowed as transport by default" {
	old_build
	unset GIT_ALLOW_PROTOCOL
	build # insteadOf leads to file://
	[ "$status" -eq 1 ]
	[[ $stderr == *"transport 'file' not allowed"* ]]
	assert_old_build
}

@test "repositories with the same name and one named Merged do not collide" {
	add_file x/shaders A.fx
	add_file y/shaders B.fx
	add_file z/shaders.git C.fx
	add_file Merged Shaders/D.fx
	sources https://example.test/x/shaders https://example.test/y/shaders/ \
		https://example.test/z/shaders.git https://example.test/Merged
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[ -d "$PROJECT/build/shaders/shaders" ]
	[ "$(names "$MERGED/Shaders")" = 'A.fx B.fx C.fx D.fx ' ]
	for name in A B C D; do [ -s "$MERGED/Shaders/$name.fx" ]; done
}

@test "a failing source is skipped, the rest is installed and the exit code is 3" {
	old_build
	add_file new Shaders/New.fx
	sources https://example.test/missing 'https://example.test/good nosuchref' https://example.test/new
	build
	[ "$status" -eq 3 ]
	[[ $stderr == *"could not fetch https://example.test/missing"* ]]
	[[ $stderr == *"could not fetch https://example.test/good (nosuchref)"* ]]
	[ "$(ls "$MERGED/Shaders")" = New.fx ]
	[ "$(names "$PROJECT/build/shaders")" = 'Merged new ' ]
	no_staging
	run tail -n +3 "$PROJECT/build/sources.log" # after the block of old_build
	[ "${#lines[@]}" -eq 2 ]
	[[ ${lines[0]} == '# '*incomplete* ]]
	[ "${lines[1]}" = "https://example.test/new $(git -C "$REPOS/new" rev-parse HEAD)" ]
}

@test "sources.log grows and an older block restores that state" {
	local log="$PROJECT/build/sources.log"
	add_file one Shaders/One.fx
	add_file two Shaders/Two.fx
	sources https://example.test/two 'https://example.test/one main'
	build
	[ "$status" -eq 0 ]
	cp "$log" "$BATS_TEST_TMPDIR/first"
	[ "$(wc -l <"$log")" -eq 3 ]
	add_file one Shaders/New.fx
	build
	[ -e "$MERGED/Shaders/New.fx" ]
	[ "$(wc -l <"$log")" -eq 6 ]
	head -n 3 "$log" | cmp - "$BATS_TEST_TMPDIR/first"
	cp "$BATS_TEST_TMPDIR/first" "$PROJECT/sources_reshade.conf"
	build
	[ "$status" -eq 0 ]
	[ "$(names "$MERGED/Shaders")" = 'One.fx Two.fx ' ]
	[ "$(tail -n 2 "$log")" = "$(tail -n 2 "$BATS_TEST_TMPDIR/first")" ]
}

@test "a sources.log that cannot be written is only a warning" {
	add_file repo Shaders/A.fx
	sources https://example.test/repo
	mkdir "$PROJECT/build/sources.log"
	build
	[ "$status" -eq 0 ]
	[[ $stderr == *"warning: could not record"* ]]
	[ -e "$MERGED/Shaders/A.fx" ]
	no_staging
}

@test "the old build survives if all sources fail" {
	old_build
	sources https://example.test/missing
	build
	[ "$status" -eq 1 ]
	assert_old_build
}

@test "the old build survives if there are no sources" {
	old_build
	for content in '' '# only a comment'; do
		sources "$content"
		build
		[ "$status" -eq 1 ]
		[[ $stderr == *"no sources"* ]]
		assert_old_build
	done
	rm "$PROJECT/sources_reshade.conf"
	build
	[ "$status" -eq 1 ]
	assert_old_build
}

@test "the old build survives if the sources contain no effects" {
	old_build
	add_file empty readme.md
	sources https://example.test/empty
	build
	[ "$status" -eq 1 ]
	assert_old_build
}

@test "the old build survives a failing parser" {
	old_build
	echo 'BEGIN { exit 1 }' >"$PROJECT/lib/parse_uniforms.awk"
	build
	[ "$status" -ne 0 ]
	assert_old_build
}

@test "the old build is restored if the swap fails half way" {
	old_build
	add_file new Shaders/New.fx
	sources https://example.test/new
	mkdir "$BATS_TEST_TMPDIR/bin"
	# Fails when the conf is moved, after the shaders were swapped.
	cat >"$BATS_TEST_TMPDIR/bin/mv" <<-'EOF'
		#!/bin/bash
		[[ ${!#} != */vkBasalt.conf ]] || exit 1
		exec /usr/bin/env -u BASH_ENV PATH="${PATH#*:}" mv "$@"
	EOF
	chmod +x "$BATS_TEST_TMPDIR/bin/mv"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" build
	[ "$status" -eq 1 ]
	assert_old_build
}

@test "the first of two files with the same name wins" {
	add_file one Shaders/Same.fx "$(uniform First 1)"
	add_file two Shaders/Same.fx "$(uniform Second 2)"
	add_file two Shaders/sub/Same.fx "$(uniform Third 3)"
	sources https://example.test/two https://example.test/one
	build
	[ "$status" -eq 0 ]
	[ "$(readlink "$MERGED/Shaders/Same.fx")" = ../../two/Shaders/Same.fx ]
	[[ $stderr == *"two/Shaders/Same.fx"*"two/Shaders/sub/Same.fx"* ]]
	[[ $stderr == *"two/Shaders/Same.fx"*"one/Shaders/Same.fx"* ]]
	has_line 'Second = 2'
	no_match 'First|Third'
}

@test "symlinks in a repository are not merged" {
	add_file repo Shaders/A.fx
	ln -s /etc/passwd "$REPOS/repo/Shaders/Evil.fx"
	add_file repo Shaders/B.fx
	sources https://example.test/repo
	build
	[ "$status" -eq 0 ]
	[ "$(names "$MERGED/Shaders")" = 'A.fx B.fx ' ]
}

@test "effect names: spaces are quoted, unusable ones are skipped" {
	add_file repo 'Shaders/My Effect.fx' "$(uniform Foo 1)"
	for name in 'a"b' 'a:b' 'a=b' 'a#b' $'a\nreshadeIncludePath = x' effects; do
		add_file repo "Shaders/$name.fx" "$(uniform Bad 1)"
	done
	sources https://example.test/repo
	build
	[ "$status" -eq 0 ]
	has_line "\"My Effect\" = \"$MERGED/Shaders/My Effect.fx\""
	has_line 'Foo = 1'
	[ "$(grep -c 'skipping it' <<<"$stderr")" -eq 6 ]
	no_match 'Bad|a"b|a:b|a=b|a#b'
	[ "$(grep -c '^reshadeIncludePath' "$CONF")" -eq 1 ]
	[ "$(grep -c '^effects' "$CONF")" -eq 1 ]
	[ "$(names "$MERGED/Shaders")" = 'My Effect.fx ' ]
}

@test "the old build survives if effects names a missing effect" {
	old_build
	add_file good 'Shaders/a=b.fx'
	head="$PROJECT/vkBasalt.conf.default.head"
	# Neither a parameter, a pattern, another case nor a skipped file is an effect.
	echo 'effects = "cas:Gone:Old:Foo:*:old::a=b:My Effect"' >"$head"
	build
	[ "$status" -eq 1 ]
	[[ $stderr == *"unknown effects: 'Gone' 'Foo' '*' 'old' '' 'a=b' 'My Effect'" ]]
	assert_old_build

	# The source of the effect fails.
	echo 'effects = New' >"$head"
	sources https://example.test/good https://example.test/missing
	build
	[ "$status" -eq 1 ]
	[[ $stderr == *"could not fetch"*"unknown effects: 'New'" ]]
	assert_old_build
}

@test "effects may name built-in, found and self-defined effects" {
	add_file repo 'Shaders/My Effect.fx'
	add_file repo Shaders/A.fx
	sources https://example.test/repo
	for effects in '"cas:dls:fxaa:smaa:deband:lut:My Effect:A:mine:Own [1]:"' 'c a s : A # :Gone' ''; do
		cat >"$PROJECT/vkBasalt.conf.default.head" <<-EOF
			${effects:+effects = Gone}
			effects = $effects
			#effects = Gone
			effects = # Gone
			mine = "/path/x.fx"
			"Own [1]" = "/path/y.fx"
		EOF
		build
		echo "$effects: $stderr"
		[ "$status" -eq 0 ]
		[ -z "$stderr" ]
	done
}

@test "unusable output of the parser does not get into the config" {
	add_file repo Shaders/A.fx
	sources https://example.test/repo
	cat >"$PROJECT/lib/parse_uniforms.awk" <<-'EOF'
		END { print "Ok\tfloat\t-1.5e-3"; print "a[$(id)]\tfloat\t1"; print "Bad\tfloat\t1 \"x"; print "Bad\tfloat\t" }
	EOF
	build
	[ "$status" -eq 0 ]
	has_line 'Ok = -1.5e-3'
	no_match 'Bad|id'
	[ "$(grep -c 'unusable parameter' <<<"$stderr")" -eq 2 ]
}

@test "a parameter named like an effect is commented out" {
	add_file repo Shaders/Vibrance.fx "$(uniform Vibrance 0.15; uniform Other 1)"
	sources https://example.test/repo
	build
	has_line '#Vibrance = 0.15 # name of an effect'
	has_line 'Other = 1'
	[ "$(grep -c '^Vibrance' "$CONF")" -eq 1 ]
}

@test "a parameter with different defaults or types is commented out" {
	add_file repo Shaders/A.fx "$(uniform Contrast 1.0; uniform Same 0.5; uniform Kind 1 int)"
	add_file repo Shaders/B.fx "$(uniform Contrast 0.0; uniform Same 0.5; uniform Kind 1 float)"
	sources https://example.test/repo
	build
	has_line '#Contrast = 1.0 # default differs between shaders'
	has_line '#Contrast = 0.0 # default differs between shaders'
	[ "$(grep -c '^#Kind = 1 #' "$CONF")" -eq 2 ]
	no_match '^(Contrast|Kind)'
	[ "$(grep -cx 'Same = 0.5' "$CONF")" -eq 2 ]
}

@test "a parameter that is a vector or computed in another shader is commented out" {
	add_file repo Shaders/A.fx "$(uniform Vec 0.5; uniform Macro 0.5; uniform Runtime 0.5)"
	add_file repo Shaders/B.fx "$(uniform Vec 'float2(1, 2)' float2; uniform Macro SOME_MACRO)
uniform float Runtime < source = \"timer\"; >;"
	sources https://example.test/repo
	build
	has_line '#Vec = 0.5 # vector or computed default in another shader'
	has_line '#Macro = 0.5 # vector or computed default in another shader'
	has_line 'Runtime = 0.5'
	[ "$(grep -c 'Vec\|Macro' "$CONF")" -eq 2 ]
}

@test "a parameter set in the head or known to vkBasalt is commented out" {
	cat >"$PROJECT/vkBasalt.conf.default.head" <<-'EOF'
		"InHead"=1 # comment
		  Spaced	= 2
		#Commented = 1
		NoValue =
	EOF
	add_file repo Shaders/A.fx "$(for name in InHead Spaced Commented NoValue \
		dlsSharpness casSharpness fxaaQualitySubpix smaaThreshold debandRange cascade enableOnLaunch \
		disabledEffects overlayKey overlayBlockInput; do uniform $name 0.1; done)"
	sources https://example.test/repo
	build
	has_line '#InHead = 0.1 # already set above'
	has_line '#Spaced = 0.1 # already set above'
	for name in dlsSharpness casSharpness fxaaQualitySubpix smaaThreshold debandRange enableOnLaunch \
		disabledEffects overlayKey overlayBlockInput; do
		has_line "#$name = 0.1 # option of vkBasalt"
	done
	for name in Commented NoValue cascade; do has_line "$name = 0.1"; done
}

@test "check: all shaders work" {
	shaders A B
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[[ $output == *"checking 2 shaders"*"checked 2 shaders: 2 work, 0 blacklisted"*"blacklist: $BLACKLIST" ]]
	[ -z "$(blacklisted)" ]
	no_match 'Blacklisted'
	[ "$(wc -l <"$FAKE.log")" -eq 1 ]
}

@test "check: a failing shader is blacklisted and comes back when it works" {
	shaders A 'My Effect' Z
	fails A 'crashed while being rendered (signal 11)'
	fails 'My Effect'
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[[ $output == *$'checked 3 shaders: 1 work, 2 blacklisted\n  A: crashed while being rendered (signal 11)\n  My Effect: does not compile\nblacklist: '* ]]
	[ "$(names "$MERGED/Shaders")" = 'Z.fx ' ]
	[ "$(blacklisted)" = $'A\tcrashed while being rendered (signal 11)\nMy Effect\tdoes not compile' ]
	has_line '# Blacklisted, not available:'
	has_line '#   A: crashed while being rendered (signal 11)'
	no_match '^A|pA|^"My'
	no_staging

	works A
	fails Z
	build
	[ "$status" -eq 0 ]
	[[ $output == *$'\nnewly blacklisted: Z\nworks again: A\n'* ]]
	[ "$(names "$MERGED/Shaders")" = 'A.fx ' ]

	build
	[[ $output != *"newly blacklisted"* ]]
	[[ $output != *"works again"* ]]
}

@test "check: blacklisted shaders that are gone from the sources are not reported" {
	shaders A B
	fails A
	build
	git -C "$REPOS/repo" rm -q Shaders/A.fx
	git -C "$REPOS/repo" commit -qm remove
	build
	[ "$status" -eq 0 ]
	[ -z "$(blacklisted)" ]
	[[ $output != *again* ]]
}

@test "check: the output is the same for every run" {
	shaders A B C
	for name in C A; do fails $name; done
	build
	cp "$BLACKLIST" "$BATS_TEST_TMPDIR/list"
	cp "$CONF" "$BATS_TEST_TMPDIR/conf"
	build
	cmp "$BLACKLIST" "$BATS_TEST_TMPDIR/list"
	cmp "$CONF" "$BATS_TEST_TMPDIR/conf"
}

@test "check: the reason does not contain the staging directory" {
	shaders A B
	fake_checker 'for f in "$@"; do printf "%s\tfailed\t%s(1): error in %s\n" "$f" "$f" "$(realpath "$f")"; break; done; shift; result "$@"'
	build
	[ "$status" -eq 0 ]
	[ "$(blacklisted)" = $'A\tA.fx(1): error in shaders/repo/Shaders/A.fx' ]
}

@test "check: reasons cannot inject config lines or terminal escapes" {
	shaders A B C
	fails A $'x\r\e[31m\e]0;title\a\tbad\xc2\x9b31m = "1" #'
	fails B ''
	fake_checker 'echo -e "note \e[31m" >&2; result "$@"'
	build
	[ "$status" -eq 0 ]
	[[ $stderr == 'fake-check: note [31m' ]]
	[ "$(blacklisted)" = $'A\tx[31m]0;titlebad31m = "1" #\nB\tunknown reason' ]
	has_line '#   A: x[31m]0;titlebad31m = "1" #'
	[[ $output != *[$'\e\a\r']* ]]
	[ -z "$(LC_ALL=C grep -P '[^\n\t -~]' "$CONF" "$BLACKLIST")" ]

	fails A "$(printf 'x%.0s' {1..5000})"
	build
	[ "$(blacklisted | head -n 1 | wc -c)" -eq 303 ]
}

@test "check: without a checker everything is used and there is a warning" {
	shaders A B
	fails A
	build
	VKBASALT_SHADER_CHECK='' build
	[ "$status" -eq 0 ]
	[[ $stderr == *"NOT checked"*"https://github.com/martin-kuenzel/vkBasalt"* ]]
	[[ $output == *"the shaders were not checked"*"no longer blacklisted, but not known to work: A"* ]]
	[ "$(names "$MERGED/Shaders")" = 'A.fx B.fx ' ]
	VKBASALT_SHADER_CHECK="$BIN/missing" build
	[ "$status" -eq 0 ]
	[[ $stderr == *"NOT checked"*"$BIN/missing"* ]]
}

@test "check: the checker is found in PATH and in ~/.local/bin" {
	shaders A B
	fails A
	unset VKBASALT_SHADER_CHECK
	mkdir -p "$HOME/.local/bin"
	mv "$BIN/fake-check" "$HOME/.local/bin/vkbasalt-shader-check"
	build
	[[ $output == *"1 blacklisted"* ]]
	mv "$HOME/.local/bin/vkbasalt-shader-check" "$BIN/"
	PATH="$BIN:$PATH" build
	[[ $output == *"1 blacklisted"* ]]
	build
	[[ $stderr == *"NOT checked"* ]]
}

@test "check: the result of a failed check is not used" {
	shaders A B C
	fails A
	for commands in 'result "$@"; exit 1' 'exit 2' 'kill -9 $$' 'result "$1" "$2"' 'result "$@" x' \
		'result "$2" "$1" "$3"' 'result "$@"; echo' 'result "$@" | tr "\t" " "' 'result "$@" | head -c -1' \
		'result "$@" | sed s/ok/okay/' 'echo; result "$@"' ':'; do
		fake_checker "$commands"
		build
		echo "$commands: $status $stderr"
		[ "$status" -eq 0 ]
		[[ $stderr == *"the check of the shaders"*"NOT checked"* ]]
		[[ $output == *"the shaders were not checked"* ]]
		[ "$(names "$MERGED/Shaders")" = 'A.fx B.fx C.fx ' ]
		[ -z "$(blacklisted)" ]
	done
}

@test "check: shaders that include a blacklisted one are checked again" {
	shaders Base Other
	add_file repo Shaders/User.fx '#include "Base.fx"'
	add_file repo Shaders/User2.fx '#include "User.fx"'
	build
	[ "$(names "$MERGED/Shaders")" = 'Base.fx Other.fx User.fx User2.fx ' ]
	fails Base
	build
	[ "$status" -eq 0 ]
	[ "$(names "$MERGED/Shaders")" = 'Other.fx ' ]
	[[ $output == *"checking again"*": Base"*"checking again"*": User"*"checked 4 shaders: 1 work, 3 blacklisted"* ]]
	[ "$(blacklisted)" = $'Base\tdoes not compile\nUser\tmissing include Base.fx\nUser2\tmissing include User.fx' ]

	user_blacklist '!Base'
	build
	[ "$(names "$MERGED/Shaders")" = 'Base.fx Other.fx User.fx User2.fx ' ]
}

@test "check: the first result is used if the second check fails" {
	shaders Base Other
	add_file repo Shaders/User.fx '#include "Base.fx"'
	fails Base
	fake_checker '(($(wc -l <"$FAKE.log") == 1)) || exit 1; result "$@"'
	build
	[ "$status" -eq 0 ]
	[[ $stderr == *"using the first result"*Base* ]]
	[ "$(names "$MERGED/Shaders")" = 'Other.fx User.fx ' ]
}

@test "check: the old build survives if all shaders are blacklisted" {
	old_build
	fails Old
	build
	[ "$status" -eq 1 ]
	[[ $stderr == *"Old: does not compile"*"all shaders are blacklisted"* ]]
	assert_old_build
	user_blacklist Old
	build --no-check
	[ "$status" -eq 1 ]
	assert_old_build
}

@test "check: a failed swap of a first build leaves nothing behind" {
	shaders A
	cat >"$BIN/mv" <<-'EOF'
		#!/bin/bash
		[[ ${!#} != */vkBasalt.conf ]] || exit 1
		exec /usr/bin/env PATH="${PATH#*:}" mv "$@"
	EOF
	chmod +x "$BIN/mv"
	PATH="$BIN:$PATH" build
	[ "$status" -eq 1 ]
	[ -z "$(ls -A "$PROJECT/build")" ]
}

@test "check: a failing source still leads to exit code 3" {
	shaders A B
	fails A
	sources https://example.test/repo https://example.test/missing
	build
	[ "$status" -eq 3 ]
	[ "$(names "$MERGED/Shaders")" = 'B.fx ' ]
}

@test "--no-check runs no check, but uses shaders_blacklist.conf" {
	shaders A B C
	add_file repo Shaders/D.fx '#include "A.fx"'
	fails B
	user_blacklist 'A'
	build --no-check
	[ "$status" -eq 0 ]
	[ ! -e "$FAKE.log" ]
	[ "$(names "$MERGED/Shaders")" = 'B.fx C.fx D.fx ' ]
	[ "$(blacklisted)" = $'A\tlisted in shaders_blacklist.conf' ]
	[[ $output == *$'the shaders were not checked, 1 blacklisted by shaders_blacklist.conf\n  A: listed in'* ]]
	[[ $stderr == *"A is blacklisted, but other shaders may include it"* ]]
}

@test "shaders_blacklist.conf: reasons, spaces, comments, CRLF, no final newline" {
	shaders A B 'My Effect' D E F
	user_blacklist '# B\r\n\r\n  \n  # B\nA\r\n  My Effect \t # too # slow\r\nD.fx # \e[31mred\nE\n!E\nF'
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[ "$(blacklisted)" = $'A\tlisted in shaders_blacklist.conf\nD\t[31mred\nF\tlisted in shaders_blacklist.conf\nMy Effect\ttoo # slow' ]
	[ "$(names "$MERGED/Shaders")" = 'B.fx E.fx ' ]
	[[ $output == *"checked 2 shaders: 2 work, 0 blacklisted, 4 blacklisted by shaders_blacklist.conf"* ]]
}

@test "shaders_blacklist.conf: !Name keeps a failing shader, but tells about it" {
	shaders A B
	fails A
	user_blacklist '! A # I like it\n'
	build
	[ "$status" -eq 0 ]
	[[ $output == *$'checked 2 shaders: 1 work, 0 blacklisted, 1 kept although not working\n  A (kept): does not compile\n'* ]]
	[ "$(names "$MERGED/Shaders")" = 'A.fx B.fx ' ]
	has_line "A = \"$MERGED/Shaders/A.fx\""
	[ -z "$(blacklisted)" ]
}

@test "shaders_blacklist.conf: unknown and invalid names are warnings" {
	shaders A
	user_blacklist 'Nope\n!Nada\n../A\n!\na[$(touch pwned)]\n\e[31m\neffects\n'
	cd "$BATS_TEST_TMPDIR"
	build
	[ "$status" -eq 0 ]
	[[ $stderr == *"there is no shader 'Nada'"*"there is no shader 'Nope'"* ]]
	[ "$(grep -c 'ignoring invalid name' <<<"$stderr")" -eq 5 ]
	[[ $stderr != *$'\e'* ]]
	[ ! -e pwned ]
	[ "$(names "$MERGED/Shaders")" = 'A.fx ' ]
}

@test "the shipped shaders_blacklist.conf has no active entries" {
	cp "$BATS_TEST_DIRNAME/../shaders_blacklist.conf" "$PROJECT/"
	shaders A Flair
	build
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	[ -z "$(blacklisted)" ]
}

@test "a blacklisted shader that the head file uses is a warning" {
	shaders A B C 'My Effect' cas Own
	for name in A B 'My Effect' cas Own; do fails "$name"; done
	cat >"$PROJECT/vkBasalt.conf.default.head" <<-'EOF'
		effects = B
		effects = "cas:My Effect" : A:C:Own # B
		disabledEffects = A
		Own = /my/Own.fx
	EOF
	build
	[ "$status" -eq 0 ]
	[ "$(wc -l <<<"$stderr")" -eq 3 ]
	[[ $stderr == *'My Effect is in "effects" of vkBasalt.conf.default.head, but is blacklisted'* ]]
	[[ $stderr == *'A is in "effects"'*'A is in "disabledEffects"'* ]]
}
