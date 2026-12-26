#!/usr/bin/env bats
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Tests for lib/parse_uniforms.awk, run against every installed awk variant.

setup() {
    PARSER="$BATS_TEST_DIRNAME/../lib/parse_uniforms.awk"
    FIXTURES="$BATS_TEST_DIRNAME/fixtures/uniforms"
    SHADER="$BATS_TEST_TMPDIR/shader.fx"
    AWKS=()
    local candidate
    for candidate in mawk gawk; do
        if command -v "$candidate" >/dev/null; then
            AWKS+=("$candidate")
        fi
    done
    [ "${#AWKS[@]}" -gt 0 ]
}

# expect [LINE...]: parse $SHADER and compare stdout with the given lines, in
# which spaces stand for the tab separators.
expect() {
    local interpreter actual expected=""
    if [ "$#" -gt 0 ]; then
        expected="$(printf '%s\n' "$@" | tr ' ' '\t')"
    fi
    for interpreter in "${AWKS[@]}"; do
        actual="$("$interpreter" -f "$PARSER" "$SHADER")" || return 1
        if [ "$actual" != "$expected" ]; then
            printf '%s: expected:\n%s\nactual:\n%s\n' \
                "$interpreter" "$expected" "$actual"
            return 1
        fi
    done
}

@test "typical shader" {
    cp "$FIXTURES/typical.fx" "$SHADER"
    mapfile -t lines < <(tr '\t' ' ' <"$FIXTURES/typical.expected")
    expect "${lines[@]}"
}

@test "empty file and file without uniforms print nothing" {
    : >"$SHADER"
    expect
    echo 'float x = 1.0;' >"$SHADER"
    expect
}

@test "all scalar types, in source order" {
    echo 'uniform uint D = 4u; uniform float B = 0.5; uniform int C = -3;
          uniform bool A = true;' >"$SHADER"
    expect "D uint 4" "B float 0.5" "C int -3" "A bool true"
}

@test "annotation placement: glued, spaced, multi-line, absent" {
    cat >"$SHADER" <<'FX'
uniform float A<ui_min=0.0;>=1.0;
uniform float B < ui_min = 0.0; > = 2.0;
uniform float
    C
<
    ui_min = 0.0;
>
    =
    3.0
;
uniform float D=4.0;
uniform float E <> = 5.0;
FX
    expect "A float 1.0" "B float 2.0" "C float 3.0" "D float 4.0" "E float 5.0"
}

@test "additional modifiers" {
    echo 'uniform extern const float A = 1.0; const uniform int B = 2;' >"$SHADER"
    expect "A float 1.0" "B int 2"
}

@test "several declarators" {
    echo 'uniform float A = 1.0, B < ui_min = 0; > = 2.0, C, D = 4.0;' >"$SHADER"
    expect "A float 1.0" "B float 2.0" "D float 4.0"
}

@test "vectors, matrices and arrays are skipped" {
    cat >"$SHADER" <<'FX'
uniform float2 A = float2(1.0, 2.0);
uniform float3 B < ui_type = "color"; > = float3(1.0, 2.0, 3.0);
uniform int2 C = 1;
uniform float4x4 D = 0;
uniform vector<float, 3> E = 1.0;
uniform float F[2] = { 1.0, 2.0 };
uniform float G[1] = 1.0;
uniform float Last = 1.0;
FX
    expect "Last float 1.0"
}

@test "uniforms without initializer or with a source are skipped" {
    cat >"$SHADER" <<'FX'
uniform int A < ui_type = "radio"; >;
uniform int B;
uniform float C < source = "timer"; >;
uniform bool D < toggle = true; source="key"; > = false;
uniform bool E < string source = "key"; > = false;
uniform float F < ui_tooltip = "source = \"timer\""; ui_source = "x"; > = 1.0;
FX
    expect "F float 1.0"
}

@test "comments are stripped" {
    cat >"$SHADER" <<'FX'
// uniform float A = 1.0;
/* uniform float B = 1.0;
uniform float C = 1.0; */
/**/ uniform /* x */ float D /* = 9.0; */ = // 8.0;
    4.0 /* 5.0 */;
///**Title**///
// drawing /\
uniform float E = 1.0; // "
uniform float F = 1.0; /* " */ uniform float G = 1.0;
FX
    expect "D float 4.0" "E float 1.0" "F float 1.0" "G float 1.0"
}

@test "string contents are ignored" {
    cat >"$SHADER" <<'FX'
uniform float A < ui_tooltip = "a; b > c = 9.0; /* // \"q\" \\"; > = 1.0;
uniform float B < ui_tooltip = "one" "two\
 uniform float X = 1.0;"; > = 2.0;
uniform float C < ui_tooltip = "uniform float Y = 1.0;"; > = 3.0;
FX
    expect "A float 1.0" "B float 2.0" "C float 3.0"
}

@test "annotation values may be expressions" {
    echo 'uniform int A < ui_max = (BUFFER_WIDTH * 0.5); ui_step = (1 > 2); > = 7;' >"$SHADER"
    expect "A int 7"
}

@test "uniform is only matched as a keyword" {
    cat >"$SHADER" <<'FX'
float non_uniform = 1.0; float uniform_x = 2.0; float uniform2 = 3.0;
void f(uniform float A = 1.0, uniform float B = 2.0) {}
FX
    expect
}

@test "directives are ignored, including continuation lines" {
    cat >"$SHADER" <<'FX'
#define MAKE(name) /* spans
    lines */ uniform float X = 1.0; \
    uniform float name = 1.0;
  # define OTHER uniform float Y = 1.0;
uniform float A <
#if __RESHADE__ < 40000
    ui_type = "drag";
#else
    ui_type = "slider";
#endif
> = 1.0;
FX
    expect "A float 1.0"
}

@test "CRLF line endings and byte order mark" {
    printf '\357\273\277#define X uniform float Y = 1.0;\r\nuniform float A <\r\n ui_tooltip = "a\\\r\nb"; > = 1.0;\r\n#define M \\\r\n uniform int Z = 1;\r\nuniform bool B = true;' >"$SHADER"
    expect "A float 1.0" "B bool true"
    printf '\357\273\277uniform float A = 1.0;' >"$SHADER"
    expect "A float 1.0"
}

@test "bytes that are invalid UTF-8" {
    printf '// \251 \377\nuniform float A < ui_label = "\351\377"; > = 1.0;\n' >"$SHADER"
    LC_ALL=C.UTF-8 expect "A float 1.0"
}

@test "float literals" {
    cat >"$SHADER" <<'FX'
uniform float A = 255.;    uniform float B = .5;      uniform float C = 1e-5;
uniform float D = 1.5f;    uniform float E = 1.F;     uniform float F = 3;
uniform float G = -0.25;   uniform float H = +2.0;    uniform float I = (1.0);
uniform float J = -(0.5);  uniform float K = ((-1.5E+3f));
FX
    expect "A float 255." "B float .5" "C float 1e-5" "D float 1.5" "E float 1." \
        "F float 3" "G float -0.25" "H float 2.0" "I float 1.0" "J float -0.5" \
        "K float -1.5E+3"
}

@test "int and uint literals" {
    cat >"$SHADER" <<'FX'
uniform int A = 0;      uniform int B = -(12);  uniform uint C = 4294967295U;
uniform int D = 1.9;    uniform int E = -2.9f;  uniform int F = 1.25e1;
uniform int G = 0x1F;   uniform int H = 010;    uniform int I = 35e-1;
FX
    expect "A int 0" "B int -12" "C uint 4294967295" "D int 1" "E int -2" \
        "F int 12" "I int 3"
}

@test "bool literals are normalised" {
    cat >"$SHADER" <<'FX'
uniform bool A = true;     uniform bool B = false;    uniform bool C = 1;
uniform bool D = 0;        uniform bool E = !true;    uniform bool F = !false;
uniform bool G = !(1);     uniform bool H = (!0);     uniform bool I = 0.0;
uniform bool J = 0.5;      uniform bool K = !!true;
FX
    expect "A bool true" "B bool false" "C bool true" "D bool false" \
        "E bool false" "F bool true" "G bool false" "H bool true" \
        "I bool false" "J bool true" "K bool true"
}

@test "defaults that are not literals are skipped" {
    cat >"$SHADER" <<'FX'
uniform float A = SOME_MACRO;      uniform float B = 1.0 / 3.0;
uniform float C = (1.0) + (2.0);   uniform float D = float(1.0);
uniform float E = 1.0.xxx;         uniform bool F = !SOME_MACRO;
uniform float G = max(1.0, 2.0);   uniform float H = -SOME_MACRO;
uniform bool I = 1 && 0;           uniform int J = !1;
uniform float Last = 1.0;
FX
    expect "Last float 1.0"
}

@test "repeated names are printed once if the values agree" {
    cat >"$SHADER" <<'FX'
uniform float A = 1.0;  uniform float A = 1.0;
uniform float B = 0.3;  uniform float B = 0.300f;
uniform bool C = !true; uniform bool C = 0;
uniform float D = -1;   uniform float D = -1.0;
FX
    expect "A float 1.0" "B float 0.3" "C bool false" "D float -1"
}

@test "repeated names are omitted if the values differ" {
    cat >"$SHADER" <<'FX'
uniform float A = 1.0;  uniform float A = 2.0;  uniform float A = 1.0;
uniform float B = 1.0;  uniform float B = -1.0;
uniform float C = 1.0;  uniform float C = SOME_MACRO;
uniform float D = 1.0;  uniform float3 D = float3(1.0, 1.0, 1.0);
uniform int E = 0;      uniform bool E = false;
FX
    expect
}

@test "a truncated declaration does not hang or print anything" {
    echo 'uniform float A < ui_min = 0.0;' >"$SHADER"
    expect
    printf 'uniform' >"$SHADER"
    expect
}

@test "all=1 also prints names with an unknown default" {
    cat >"$SHADER" <<'FX'
uniform float A = 1.0;         uniform float2 B = float2(1.0, 2.0);
uniform float C = SOME_MACRO;  uniform float D;
uniform float E < source = "timer"; >;
uniform float F = 1.0;         uniform float F = 2.0;
FX
    for interpreter in "${AWKS[@]}"; do
        run "$interpreter" -v all=1 -f "$PARSER" "$SHADER"
        [ "$status" -eq 0 ]
        [ "$output" = $'A\tfloat\t1.0\nB\tfloat2\t\nC\tfloat\t\nF\tfloat\t' ]
    done
}
