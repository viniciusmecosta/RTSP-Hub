import ctypes
from pathlib import Path
import sys

EVENT_SHUTDOWN = 1
EVENT_END_FILE = 7
END_FILE_EOF = 0


class Event(ctypes.Structure):
    _fields_ = [
        ('event_id', ctypes.c_int),
        ('error', ctypes.c_int),
        ('reply_userdata', ctypes.c_uint64),
        ('data', ctypes.c_void_p),
    ]


class EndFile(ctypes.Structure):
    _fields_ = [('reason', ctypes.c_int), ('error', ctypes.c_int)]


def play(library, seconds=30):
    mpv = ctypes.CDLL(str(library))
    mpv.mpv_create.restype = ctypes.c_void_p
    mpv.mpv_wait_event.restype = ctypes.POINTER(Event)
    mpv.mpv_wait_event.argtypes = [ctypes.c_void_p, ctypes.c_double]
    mpv.mpv_set_option_string.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    mpv.mpv_initialize.argtypes = [ctypes.c_void_p]
    mpv.mpv_command.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_char_p)]
    mpv.mpv_terminate_destroy.argtypes = [ctypes.c_void_p]
    handle = mpv.mpv_create()
    if not handle:
        raise RuntimeError('mpv_create falhou')
    try:
        for name, value in ((b'vo', b'null'), (b'ao', b'null'), (b'untimed', b'yes')):
            if mpv.mpv_set_option_string(handle, name, value) < 0:
                raise RuntimeError(f'opção {name.decode()} recusada')
        if mpv.mpv_initialize(handle) < 0:
            raise RuntimeError('mpv_initialize falhou')
        source = b'av://lavfi:testsrc2=size=640x360:rate=25:duration=2'
        command = (ctypes.c_char_p * 3)(b'loadfile', source, None)
        if mpv.mpv_command(handle, command) < 0:
            raise RuntimeError('loadfile falhou')
        for _ in range(seconds * 1000):
            event = mpv.mpv_wait_event(handle, 1.0).contents
            if event.event_id == EVENT_END_FILE:
                end = ctypes.cast(event.data, ctypes.POINTER(EndFile)).contents
                if end.reason != END_FILE_EOF:
                    raise RuntimeError(f'reprodução terminou com motivo {end.reason} e erro {end.error}')
                return
            if event.event_id == EVENT_SHUTDOWN:
                raise RuntimeError('mpv encerrou antes do fim da reprodução')
        raise RuntimeError('reprodução não terminou')
    finally:
        mpv.mpv_terminate_destroy(handle)


def main():
    if len(sys.argv) != 2:
        print('Uso: verify_linux_mpv.py <pasta lib do aplicativo>', file=sys.stderr)
        return 2
    libraries = sorted(Path(sys.argv[1]).glob('libmpv.so.*'))
    if not libraries:
        print('libmpv ausente do pacote', file=sys.stderr)
        return 1
    try:
        play(libraries[0])
    except (OSError, RuntimeError) as error:
        print(error, file=sys.stderr)
        return 1
    print(f'{libraries[0].name}: vídeo decodificado até o fim')
    return 0


if __name__ == '__main__':
    sys.exit(main())
