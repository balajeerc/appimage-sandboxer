import os, struct, sys, zlib
try:
    import gi
    gi.require_version("Gio", "2.0")
    from gi.repository import Gio, GLib
except Exception:
    sys.exit(3)                                   # no PyGObject: the notification alone
label, names, icon, main_pid = sys.argv[1:5]

def start_time(pid):                              # tells a PID from a later reuse of it
    try:
        with open("/proc/%s/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[19]
    except (OSError, IndexError):
        return None
main_start = start_time(main_pid)
if main_start is None:
    sys.exit(0)

def png_argb(path, limit=512, size=64):           # icon.png (checked a PNG) -> ARGB32, or None
    try:
        with open(path, "rb") as f:
            data = f.read(5000001)
        if len(data) > 5000000 or data[:8] != b"\x89PNG\r\n\x1a\n":
            return None
        pos, idat, hdr, plte, trns = 8, [], None, b"", b""
        while pos + 8 <= len(data):
            ln, typ = struct.unpack(">I4s", data[pos:pos + 8])
            body = data[pos + 8:pos + 8 + ln]
            pos += 12 + ln
            if typ == b"IHDR":
                hdr = struct.unpack(">IIBBBBB", body[:13])
            elif typ == b"IDAT":
                idat.append(body)
            elif typ == b"PLTE":
                plte = body
            elif typ == b"tRNS":
                trns = body
            elif typ == b"IEND":
                break
        if hdr is None:
            return None
        w, h, depth, ctype, _, _, interlace = hdr
        bpp = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(ctype)
        if depth != 8 or bpp is None or interlace or not (0 < w <= limit and 0 < h <= limit):
            return None                           # other kinds: the generic icon
        if ctype == 3 and not plte:
            return None
        stride = w * bpp
        need = (stride + 1) * h
        raw = zlib.decompressobj().decompress(b"".join(idat), need)
        if len(raw) < need:
            return None
        rows, prev = [], bytearray(stride)
        for y in range(h):
            ft = raw[y * (stride + 1)]
            ln = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
            if ft == 1:
                for i in range(bpp, stride):
                    ln[i] = (ln[i] + ln[i - bpp]) & 255
            elif ft == 2:
                for i in range(stride):
                    ln[i] = (ln[i] + prev[i]) & 255
            elif ft == 3:
                for i in range(stride):
                    ln[i] = (ln[i] + ((ln[i - bpp] if i >= bpp else 0) + prev[i]) // 2) & 255
            elif ft == 4:
                for i in range(stride):
                    a = ln[i - bpp] if i >= bpp else 0
                    b = prev[i]
                    c = prev[i - bpp] if i >= bpp else 0
                    p = a + b - c
                    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                    ln[i] = (ln[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
            elif ft != 0:
                return None
            rows.append(ln)
            prev = ln
        n = min(size, max(w, h))
        out = bytearray()
        for oy in range(n):
            row = rows[oy * h // n]
            for ox in range(n):
                i = (ox * w // n) * bpp
                if ctype == 6:
                    out += bytes((row[i + 3], row[i], row[i + 1], row[i + 2]))
                elif ctype == 2:
                    out += bytes((255, row[i], row[i + 1], row[i + 2]))
                elif ctype == 3:
                    k = row[i]
                    rgb = plte[3 * k:3 * k + 3] or b"\0\0\0"
                    out += bytes((trns[k] if k < len(trns) else 255,)) + rgb
                else:
                    a = row[i + 1] if ctype == 4 else 255
                    out += bytes((a, row[i], row[i], row[i]))
        return n, bytes(out)
    except Exception:
        return None

pix = png_argb(icon) if icon else None
pixmaps = [(pix[0], pix[0], pix[1])] if pix else []
title = label + " (sandboxed)"
info = "Still running:" + names
STOP, INFO, SEP = 1, 2, 3

XML = """<node>
<interface name="org.kde.StatusNotifierItem">
 <property name="Category" type="s" access="read"/>
 <property name="Id" type="s" access="read"/>
 <property name="Title" type="s" access="read"/>
 <property name="Status" type="s" access="read"/>
 <property name="WindowId" type="i" access="read"/>
 <property name="IconName" type="s" access="read"/>
 <property name="IconPixmap" type="a(iiay)" access="read"/>
 <property name="OverlayIconName" type="s" access="read"/>
 <property name="AttentionIconName" type="s" access="read"/>
 <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
 <property name="ItemIsMenu" type="b" access="read"/>
 <property name="Menu" type="o" access="read"/>
 <method name="ContextMenu"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="SecondaryActivate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
 <method name="Scroll"><arg type="i" direction="in"/><arg type="s" direction="in"/></method>
</interface>
<interface name="com.canonical.dbusmenu">
 <property name="Version" type="u" access="read"/>
 <property name="TextDirection" type="s" access="read"/>
 <property name="Status" type="s" access="read"/>
 <property name="IconThemePath" type="as" access="read"/>
 <method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
  <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/></method>
 <method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/>
  <arg type="a(ia{sv})" direction="out"/></method>
 <method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="out"/></method>
 <method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/><arg type="v" direction="in"/>
  <arg type="u" direction="in"/></method>
 <method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
 <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
 <method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/>
  <arg type="ai" direction="out"/></method>
 <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
</interface>
</node>"""
node = Gio.DBusNodeInfo.new_for_xml(XML)
V = GLib.Variant
loop = GLib.MainLoop()

def mnemonic_free(s):                             # "_" marks a keyboard shortcut in menus
    return s.replace("_", "__")
def item_props(i):
    if i == STOP:
        return {"label": V("s", mnemonic_free("Stop " + label)), "icon-name": V("s", "process-stop")}
    if i == INFO:
        return {"label": V("s", mnemonic_free(info[:120])), "enabled": V("b", False)}
    if i == SEP:
        return {"type": V("s", "separator")}
    return {}
ORDER = (INFO, SEP, STOP)

def sni_prop(name):
    return {
        "Category": V("s", "ApplicationStatus"), "Id": V("s", "appimage-sandbox-" + main_pid),
        "Title": V("s", title), "Status": V("s", "Active"), "WindowId": V("i", 0),
        "IconName": V("s", "" if pixmaps else "application-x-executable"),
        "IconPixmap": V("a(iiay)", pixmaps), "OverlayIconName": V("s", ""), "AttentionIconName": V("s", ""),
        "ToolTip": V("(sa(iiay)ss)", ("" if pixmaps else "application-x-executable", pixmaps,
                                       title + " is still running",
                                       "The app has closed, but processes it started are still running in its sandbox:" + names)),
        "ItemIsMenu": V("b", True), "Menu": V("o", "/MenuBar"),
    }.get(name)
def menu_prop(name):
    return {"Version": V("u", 3), "TextDirection": V("s", "ltr"), "Status": V("s", "normal"),
            "IconThemePath": V("as", [])}.get(name)

def stop():
    print("stop", flush=True)
    GLib.idle_add(loop.quit)

def sni_call(conn, sender, path, iface, method, params, inv):
    inv.return_value(None)
def menu_call(conn, sender, path, iface, method, params, inv):
    try:
        if method == "GetLayout":
            kids = [V("(ia{sv}av)", (i, item_props(i), [])) for i in ORDER]
            inv.return_value(V("(u(ia{sv}av))", (1, (0, {"children-display": V("s", "submenu")}, kids))))
        elif method == "GetGroupProperties":
            ids = params.unpack()[0] or list(ORDER)
            inv.return_value(V("(a(ia{sv}))", ([(i, item_props(i)) for i in ids if i in ORDER],)))
        elif method == "GetProperty":
            i, name = params.unpack()
            inv.return_value(V("(v)", (item_props(i).get(name, V("s", "")),)))
        elif method == "Event":
            i, ev = params.unpack()[:2]
            inv.return_value(None)
            if i == STOP and ev == "clicked":
                stop()
        elif method == "EventGroup":
            for i, ev, _, _ in params.unpack()[0]:
                if i == STOP and ev == "clicked":
                    stop()
            inv.return_value(V("(ai)", ([],)))
        elif method == "AboutToShow":
            inv.return_value(V("(b)", (False,)))
        elif method == "AboutToShowGroup":
            inv.return_value(V("(aiai)", ([], [])))
        else:
            inv.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method)
    except Exception as e:
        inv.return_dbus_error("org.freedesktop.DBus.Error.Failed", str(e)[:200])

try:
    bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    reg = getattr(bus, "register_object_with_closures2", None) or bus.register_object   # (GLib < 2.84)
    reg("/StatusNotifierItem", node.lookup_interface("org.kde.StatusNotifierItem"),
        sni_call, lambda c, s, p, i, n: sni_prop(n), None)
    reg("/MenuBar", node.lookup_interface("com.canonical.dbusmenu"),
        menu_call, lambda c, s, p, i, n: menu_prop(n), None)
    me = "org.kde.StatusNotifierItem-%d-1" % os.getpid()
    bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
                  V("(su)", (me, 4)), None, Gio.DBusCallFlags.NONE, 5000, None)
except Exception:
    sys.exit(4)                                   # no session bus

WATCHER = ("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher", "org.kde.StatusNotifierWatcher",
           "RegisterStatusNotifierItem")
try:                                              # with the tray
    bus.call_sync(*WATCHER, V("(s)", (me,)), None, Gio.DBusCallFlags.NONE, 5000, None)
except Exception:
    sys.exit(5)                                   # no tray on this desktop
owner = [bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetNameOwner",
                       V("(s)", (WATCHER[0],)), None, Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]]
def appeared(conn, name, new_owner):              # again, when the tray restarts (a new owner)
    if new_owner != owner[0]:
        owner[0] = new_owner
        conn.call(*WATCHER, V("(s)", (me,)), None, Gio.DBusCallFlags.NONE, 5000, None, None, None)
Gio.bus_watch_name_on_connection(bus, WATCHER[0], Gio.BusNameWatcherFlags.NONE, appeared, None)

def still_there():                                # the sandbox ended some other way
    if start_time(main_pid) != main_start:
        loop.quit()
        return False
    return True
GLib.timeout_add_seconds(2, still_there)
loop.run()
