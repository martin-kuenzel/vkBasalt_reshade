# SPDX-License-Identifier: GPL-3.0-or-later
#
# Extract the default values of scalar uniforms from a ReShade FX shader.
#
# Usage:  awk -f lib/parse_uniforms.awk FILE.fx
# Output: one line per uniform in source order: NAME<TAB>TYPE<TAB>VALUE
#         TYPE is float, int, uint or bool.
#
# Only values that are certain are printed. Left out are vectors (vkBasalt sets
# all components of a vector to the one configured value), matrices, arrays,
# runtime values (`source` annotation), defaults that are not plain literals,
# and names declared several times with different defaults.
#
# With `-v all=1` the names left out although they have a default are printed,
# too, with an empty VALUE. A config key of such a name would change them, so
# the caller needs them to detect conflicts between shaders.
#
# The input lines are first split into tokens, dropping comments and
# preprocessor directives; END then parses the declarations. #if conditions are
# not evaluated and macros are not expanded.
#
# Works in mawk and gawk. Numbers from the shader are handled as strings or
# integers only, because "1.5" + 0 can depend on the locale.

function add_token(text) {
    if (!in_directive)
        tok[++ntok] = text
}

# Split one line into tokens. in_comment, in_string and in_directive carry over
# to the next line.
function tokenize(line,    len) {
    while (line != "") {
        if (in_comment) {
            if (!match(line, /\*\//))
                return
            in_comment = 0
            len = RSTART + 1
        } else if (in_string) {
            # Search for the delimiter instead of matching the contents, which
            # may hold bytes that are invalid in the current locale.
            if (!match(line, /["\\]/))
                break
            len = RSTART
            if (substr(line, len, 1) == "\"")
                in_string = 0
            else if (len == length(line))
                return                      # string continues on the next line
            else
                len++                       # skip the escaped character
        } else if (match(line, /^[ \t\f\v]+/)) {
            len = RLENGTH
        } else if (line ~ /^\/\//) {
            break
        } else if (line ~ /^\/\*/) {
            in_comment = 1
            len = 2
        } else if (line ~ /^"/) {
            in_string = 1
            add_token("\"")                 # the contents are never needed
            len = 1
        } else if (line == "\\") {
            return                          # line continuation
        } else {
            # Identifier, number (with any trailing characters, so that 0x1F or
            # 1.xxx stay in one piece) or a single other character.
            if (match(line, /^[A-Za-z_][A-Za-z0-9_]*/) ||
                match(line, /^\.?[0-9][0-9.]*([eE][+-]?[0-9]+)?[A-Za-z0-9_.]*/))
                len = RLENGTH
            else
                len = 1
            add_token(substr(line, 1, len))
        }
        line = substr(line, len + 1)
    }
    if (!in_comment)
        in_string = in_directive = 0
}

# Numeric value of an unsigned decimal literal, using integer conversions only.
function to_number(text,    exponent, point) {
    exponent = 0
    if (match(text, /[eE]/)) {
        exponent = substr(text, RSTART + 1) + 0
        text = substr(text, 1, RSTART - 1)
    }
    point = index(text, ".")
    if (point) {
        exponent -= length(text) - point
        sub(/\./, "", text)
    }
    return exponent < 0 ? text / 10 ^ -exponent : text * 10 ^ exponent
}

# Value of the expression tok[first..last] as `type`, or "" if it is not a
# literal with optional parentheses and prefix operators.
function literal(first, last, type,    text, sign, inverted, truth) {
    sign = ""
    inverted = 0
    for (; first < last; first++) {
        if (tok[first] == "(" && tok[last] == ")")
            last--
        else if (tok[first] == "-")
            sign = sign == "" ? "-" : ""
        else if (tok[first] == "!" && type == "bool")
            inverted = !inverted
        else if (tok[first] != "+")
            return ""
    }
    if (first != last)
        return ""
    text = tok[first]

    if (type == "bool" && text ~ /^(true|false)$/) {
        truth = text == "true"
    } else {
        if (text !~ /^([0-9]+[uU]?|([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?[fF]?)$/)
            return ""
        sub(/[uUfF]$/, "", text)
        if (text ~ /^0[0-9]+$/)             # octal
            return ""
        truth = to_number(text) != 0
    }

    if (type == "bool")
        return truth != inverted ? "true" : "false"
    if (type != "float" && text ~ /[.eE]/)
        text = sprintf("%.0f", int(to_number(text)))
    return sign text
}

# The functions below advance the global cursor `p` through tok[].

# Skip the annotation block at the cursor. Returns 1 if it has a `source`.
function skip_annotation(    depth, has_source) {
    depth = has_source = 0
    for (p++; p <= ntok; p++) {
        if (tok[p] == "(")
            depth++
        else if (tok[p] == ")")
            depth--
        else if (tok[p] == "source" && tok[p + 1] == "=")
            has_source = 1
        else if (tok[p] == ">" && depth <= 0) {
            p++
            break
        }
    }
    return has_source
}

# Skip the initializer at the cursor, up to the `;` or `,` that ends it, and
# return its value as in literal().
function parse_initializer(type,    first, depth) {
    first = ++p
    depth = 0
    for (; p <= ntok; p++) {
        if (tok[p] ~ /^[({]$/)
            depth++
        else if (tok[p] ~ /^[)}]$/)
            depth--
        else if (tok[p] == ";" || (tok[p] == "," && depth <= 0))
            break
    }
    return literal(first, p - 1, type)
}

function same_value(a, b) {
    if (a == b)
        return 1
    if (a !~ /^-?[0-9.]/ || b !~ /^-?[0-9.]/ || (a ~ /^-/) != (b ~ /^-/))
        return 0
    sub(/^-/, "", a)
    sub(/^-/, "", b)
    return to_number(a) == to_number(b)
}

# Remember a declaration. The value is "?" if the default is unknown and empty
# if there is none.
function record(name, type, value) {
    if (!(name in values)) {
        names[++nnames] = name
        types[name] = type
        values[name] = value
    } else if (!same_value(values[name], value)) {
        values[name] = "?"
    }
}

# Parse the declaration whose `uniform` keyword is just before the cursor.
function parse_uniform(    type, name, runtime, has_default, value) {
    while (tok[p] ~ /^(uniform|extern|static|const|volatile|precise)$/)
        p++
    type = tok[p++]
    do {
        name = tok[p]
        if (name !~ /^[A-Za-z_]/)
            return
        p++
        runtime = 0
        while (tok[p] == "<")
            if (skip_annotation())
                runtime = 1
        has_default = tok[p] == "="
        value = has_default ? parse_initializer(type) : ""
        if (runtime || type !~ /^(float|int|uint|bool)$/)
            value = ""
        if (value == "" && has_default)
            value = "?"
        record(name, type, value)
    } while (tok[p++] == ",")
}

NR == 1 { sub(/^\357\273\277/, "") }        # UTF-8 byte order mark

{
    sub(/\r$/, "")
    if (!in_comment && !in_string && /^[ \t]*#/)
        in_directive = 1
    tokenize($0)
}

END {
    p = 1
    while (p <= ntok)
        # After `(` or `,` it is a function parameter, not a declaration.
        if (tok[p++] == "uniform" && tok[p - 2] !~ /^[(,]$/)
            parse_uniform()

    for (i = 1; i <= nnames; i++) {
        value = values[names[i]]
        if (value == "?" && all)
            value = ""
        else if (value == "" || value == "?")
            continue
        printf "%s\t%s\t%s\n", names[i], types[names[i]], value
    }
}
