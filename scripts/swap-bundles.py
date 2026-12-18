"""Atomically exchange two existing bundle directories on macOS."""
import ctypes
import os
from pathlib import Path
import sys


def exchange(first, second):
    for path in (first, second):
        if path.is_symlink() or not path.is_dir():
            raise ValueError('Expected two existing bundle directories')
    swap = ctypes.CDLL(None, use_errno=True).renamex_np
    swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    swap.restype = ctypes.c_int
    if swap(os.fsencode(first), os.fsencode(second), 0x00000002):  # sys/stdio.h RENAME_SWAP
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))


if __name__ == '__main__':
    first, second = sys.argv[1:]
    exchange(Path(first), Path(second))
