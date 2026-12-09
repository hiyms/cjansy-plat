package std.core

public interface Any {}

public class Object <: Any {}

public struct String {}

public struct Array<T> {}

public enum Option<T> {
    Some(T) | None
}
