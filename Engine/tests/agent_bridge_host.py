"""LAD's side of the folder through which the tool adapter reaches it."""
import fcntl
import functools
import os


def hold_bridge(control):
    """Lock the bridge folder as LAD does while it runs; returns what ends that."""
    descriptor = os.open(control, os.O_RDONLY | os.O_CLOEXEC)
    fcntl.flock(descriptor, fcntl.LOCK_EX)
    return functools.partial(os.close, descriptor)


def is_awaited(request):
    """Whether an adapter still waits for LAD's answer to this request file."""
    with open(request, 'rb') as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False
