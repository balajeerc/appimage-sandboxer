# A stand-in desktop tray (org.kde.StatusNotifierWatcher) on a private session
# bus. When an item registers it prints the item's title, tooltip and menu
# labels, and, with --click-stop, clicks the menu entry whose label starts
# with "Stop". Prints "READY" once it owns the watcher name.
import sys
import gi
gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

CLICK = "--click-stop" in sys.argv
V = GLib.Variant
XML = """<node><interface name="org.kde.StatusNotifierWatcher">
 <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
 <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
 <property name="ProtocolVersion" type="i" access="read"/>
 <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
</interface></node>"""
loop = GLib.MainLoop()
seen = set()

def out(*a):
    print(*a, flush=True)

def inspect(bus, name):
    def get(path, iface, prop):
        return bus.call_sync(name, path, "org.freedesktop.DBus.Properties", "Get", V("(ss)", (iface, prop)),
                             None, Gio.DBusCallFlags.NONE, 5000, None).unpack()[0]
    sni = "org.kde.StatusNotifierItem"
    out("TITLE", get("/StatusNotifierItem", sni, "Title"))
    tip = get("/StatusNotifierItem", sni, "ToolTip")
    out("TOOLTIP", tip[2], "|", tip[3])
    pix = get("/StatusNotifierItem", sni, "IconPixmap")
    out("PIXMAP", " ".join("%dx%d:%d" % (w, h, len(d)) for w, h, d in pix) or "none")
    if pix:
        w, h, d = pix[0]
        out("PIXEL0", " ".join(str(b) for b in d[:4]))
    menu = get("/StatusNotifierItem", sni, "Menu")
    rev, layout = bus.call_sync(name, menu, "com.canonical.dbusmenu", "GetLayout", V("(iias)", (0, -1, [])),
                                None, Gio.DBusCallFlags.NONE, 5000, None).unpack()
    stop_id = None
    for i, props, _ in layout[2]:
        lab = props.get("label", "-" + props.get("type", ""))
        out("MENU", i, lab, "" if props.get("enabled", True) else "(disabled)")
        if lab.startswith("Stop"):
            stop_id = i
    if CLICK and stop_id is not None:
        bus.call_sync(name, menu, "com.canonical.dbusmenu", "Event", V("(isvu)", (stop_id, "clicked", V("s", ""), 0)),
                      None, Gio.DBusCallFlags.NONE, 5000, None)
        out("CLICKED")
    return False

def call(conn, sender, path, iface, method, params, inv):
    name = params.unpack()[0]
    inv.return_value(None)
    out("REGISTERED")
    if name not in seen:
        seen.add(name)
        GLib.idle_add(inspect, conn, name)

def prop(conn, sender, path, iface, name):
    return {"IsStatusNotifierHostRegistered": V("b", True), "ProtocolVersion": V("i", 0),
            "RegisteredStatusNotifierItems": V("as", sorted(seen))}[name]

bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
(getattr(bus, "register_object_with_closures2", None) or bus.register_object)("/StatusNotifierWatcher",
                    Gio.DBusNodeInfo.new_for_xml(XML).lookup_interface("org.kde.StatusNotifierWatcher"),
                    call, prop, None)
bus.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
              V("(su)", ("org.kde.StatusNotifierWatcher", 4)), None, Gio.DBusCallFlags.NONE, 5000, None)
out("READY")
loop.run()
