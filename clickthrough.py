#!/usr/bin/env python3
# ~/.config/conky/clickthrough.py <window-id>
# Gives an X11 window an empty INPUT shape, so the mouse ignores it completely and
# clicks / scrolls / hovers reach whatever window is underneath. Drawing is unchanged.
# Needs only libX11 + libXfixes (both present on any desktop that runs conky).
import ctypes, ctypes.util, sys, time

def log(msg):
    try:
        with open('/tmp/conky_hud_clickthrough.log', 'a') as f:
            f.write(time.strftime('%H:%M:%S ') + msg + '\n')
    except OSError:
        pass

def load(name, fallback):
    return ctypes.CDLL(ctypes.util.find_library(name) or fallback)

try:
    wid = int(sys.argv[1], 0)
    x11 = load('X11', 'libX11.so.6')
    xfx = load('Xfixes', 'libXfixes.so.3')

    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XSync.argtypes = [ctypes.c_void_p, ctypes.c_int]
    x11.XCloseDisplay.argtypes = [ctypes.c_void_p]
    xfx.XFixesCreateRegion.restype = ctypes.c_ulong
    xfx.XFixesCreateRegion.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int]
    xfx.XFixesSetWindowShapeRegion.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int,
                                               ctypes.c_int, ctypes.c_int, ctypes.c_ulong]
    xfx.XFixesDestroyRegion.argtypes = [ctypes.c_void_p, ctypes.c_ulong]

    dpy = x11.XOpenDisplay(None)
    if not dpy:
        raise RuntimeError('cannot open DISPLAY')
    SHAPE_INPUT = 2
    region = xfx.XFixesCreateRegion(dpy, None, 0)          # empty region = no input area
    xfx.XFixesSetWindowShapeRegion(dpy, wid, SHAPE_INPUT, 0, 0, region)
    xfx.XFixesDestroyRegion(dpy, region)
    x11.XSync(dpy, 0)
    x11.XCloseDisplay(dpy)
    log('click-through set on window 0x%x' % wid)
except Exception as e:                                       # never break the HUD
    log('FAILED: %r' % (e,))
