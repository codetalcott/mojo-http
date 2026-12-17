"""`Fd`: a file descriptor as the fork passes it between its own functions,
an integer with a name.

It is the fork's and not the stdlib's because every use here is the
integer: handed to a syscall this tree declares, registered with a
backend, passed to another process. The stdlib's type has moved under it
twice: 1.2.0 renamed `FileDescriptor` to `RawFileDescriptor` and narrowed
its integer, and 1.3.0's aborts on a negative value and gives the integer
back through no public name. Here `Fd(-1)` is a legal value and means no
descriptor: a loop with no listener holds it, and a socket already closed.
"""

from std.ffi import c_int


@fieldwise_init
struct Fd(TrivialRegisterPassable):
    """One descriptor, owning nothing: whoever opened it closes it."""

    var value: c_int
    """The integer the kernel knows it by; negative for none."""
