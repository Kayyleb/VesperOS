# vesper-screen-reader.sh
#
# The screen reader is at login as it was left. KDE's shortcut for it (Meta+Alt+S) starts and
# stops Orca, but never saves that where KDE looks at login (kaccessrc). It does write it to the
# desktop's other store of settings (dconf), at once, as System Settings does too. So that one is
# the one to believe, and is copied here before the session starts (kwriteconfig6 leaves a file
# alone that says the same already). An account that never had a session has nothing there, and
# what kaccessrc says stays. System Settings' button for Orca's own options starts Orca and turns
# it on there too.
#
# Plasma reads this file into a shell of its own (". file"): nothing here may stop that shell.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
# shellcheck shell=sh
(
	left=$(dconf read /org/gnome/desktop/a11y/applications/screen-reader-enabled 2>/dev/null)
	case $left in true | false) ;; *) exit 0 ;; esac
	kwriteconfig6 --file kaccessrc --group ScreenReader --key Enabled "$left"
) || :
