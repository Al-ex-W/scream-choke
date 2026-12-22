# dmgbuild settings: what the DMG window looks like. Used by scripts/build-dmg.sh.
app = defines["app"]

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}

# The design is 660x420, plus the title bar. The background runs past that, so a bigger window has no white edges.
window_rect = ((300, 260), (660, 452))
background = defines["background"]
default_view = "icon-view"
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
arrange_by = None
icon_size = 128
text_size = 13
icon_locations = {
    "scream-choke.app": (170, 212),
    "Applications": (490, 212),
}
