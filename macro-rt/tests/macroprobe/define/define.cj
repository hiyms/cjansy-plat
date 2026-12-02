macro package define

import std.ast.*

public macro M(input: Tokens): Tokens {
    input
}

public macro GenClass(input: Tokens): Tokens {
    quote(class Generated {})
}

public macro GenVar(input: Tokens): Tokens {
    quote(var a_gen_var = 1)
}

public macro Derive(attr: Tokens, input: Tokens) {
    quote($input)
}

public macro Diag(input: Tokens): Tokens {
    diagReport(DiagReportLevel.ERROR, input, "probe diagnostic", "probe hint")
    input
}

public macro Outer(input: Tokens): Tokens {
    quote(inject_$input)
}
