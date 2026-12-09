package example

public func greet(name: String): String {
    name
}

public func length(name: String): Int64 {
    name.size
}

public func is_empty(name: String): Bool {
    name.isEmpty()
}

public func unwrap(value: Option<Int64>): Int64 {
    value.getOrThrow()
}

public func count(values: Array<Int64>): Int64 {
    values.size
}
