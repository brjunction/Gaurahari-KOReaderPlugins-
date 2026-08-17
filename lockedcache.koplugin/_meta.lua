local _ = require("gettext")
return {
    name = "lockedcache",
    fullname = _("Permanent Cache"),
    description = _([[Protects the crengine render cache of specific books (e.g. large EPUBs) from KOReader's automatic cache cleanup, so they keep opening fast after the first render.]]),
}
