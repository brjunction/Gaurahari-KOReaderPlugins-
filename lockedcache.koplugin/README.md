# Permanent Cache for KOReader

A KOReader plugin that stops the reader's render cache for specific
books — usually large EPUBs — from being auto-deleted, so a book that
takes minutes to load the first time keeps opening in seconds after
that, forever.

## The problem it solves

KOReader (via its `crengine` rendering backend) has to parse the
entire HTML/CSS of a reflowable book and lay out every page before it
can show you anything. For a large EPUB (say, a 30MB study Bible, or a
12,000-page text file) that first pass can take minutes and use up to
~1GB of RAM. Once it's done, the result is written to a cache file
under `cache/cr3cache/` in KOReader's data directory, and re-opening
that same book afterwards is 10–50x faster because it just reads the
cache instead of re-parsing.

The catch: `cr3cache/` has a size limit (64MB by default), and
KOReader automatically deletes the least-recently-used cache files
once that limit is hit. If you don't open a big book often, its cache
eventually gets evicted, and the next open goes back to being slow.

This plugin lets you flag specific books so their cache is never
evicted.

## How it actually works

Cache files live in one shared, size-limited folder
(`cache/cr3cache/`), and the *engine-level* cache configuration
(`cre.initCache(...)`) is set up exactly once, when KOReader starts —
it is not something meant to be re-run per book while the app is
running; the crengine binding is a global singleton, and re-initializing
it mid-session is a known source of memory leaks.

So instead of touching the render engine at all, this plugin works
purely at the filesystem level:

1. **Lock a book** (from the reader's menu). This just writes a flag
   into that book's own `.sdr/metadata.lua` settings file — the same
   mechanism KOReader already uses for bookmarks, fonts, etc.
2. **When you close a locked book**, the plugin copies whatever cache
   file(s) were written for it in `cr3cache/` into a separate folder,
   `locked_cache/`, that KOReader's cleaner never looks at.
3. **When you open any book**, the plugin checks: is it locked, and is
   its cache currently missing from `cr3cache/` (e.g. the cleaner
   deleted it)? If so, it copies the backed-up file back into
   `cr3cache/` *before* KOReader opens the document, so the engine
   finds it already there and loads fast, exactly as if it had never
   been evicted.

No engine re-initialization ever happens after startup. It's file
copying, triggered on open/close events.

## Installation

1. Download the plugin folder (`lockedcache.koplugin`).
2. Copy it into KOReader's `plugins/` directory.
3. Restart KOReader.

## Usage

1. Open the book you want to protect.
2. Tap the top menu → **Tools → Permanent cache → Lock cache for this
   book**.
3. Close the book normally (or just navigate away) — this is when the
   backup actually happens, so the first close after locking matters.
4. From then on, that book's cache survives no matter how much other
   reading you do or how full `cr3cache/` gets.

Also under **Tools → Permanent cache**:
- **Cache status** — shows whether the current book is locked and how
  much backup data exists in total.
- **Clear all locked caches** — deletes the backup copies to reclaim
  space. The lock flags themselves are kept, so those books simply get
  backed up again the next time you close them (after their next
  render).

## Does it affect memory?

No, not in any lasting way. It doesn't touch the render engine's
memory configuration and never calls its init/re-init routines
mid-session — the specific behavior that's known to leak. The only
runtime memory it uses is Lua's own, for holding directory listings
and file paths during the copy, which is freed immediately after. It
also forces a `collectgarbage()` pass on closing a locked book, which
is a small net positive, not a cost.

## Does it affect CPU / feel slow?

There's a real but narrow cost, worth being upfront about:

- **On close of a locked book:** the plugin copies the cache file(s)
  for that book from `cr3cache/` to `locked_cache/`. This is disk I/O
  proportional to the cache file's size (which is usually smaller than
  the book itself — a compressed render cache, not the raw text). For
  a 30MB EPUB this is typically a few MB to low tens of MB, copied
  once. On e-ink devices with slow storage this can add a brief pause
  when closing that specific book — not on every book, not while
  reading, not on every page turn.
- **On open of any book:** the plugin does a cheap check (a docsettings
  read, and a directory listing) to see if that book is locked and
  whether its cache needs restoring. If it's not locked, this is
  negligible. If it is locked and the cache is already present and
  current, nothing is copied. Restoration I/O only happens after the
  cleaner has actually evicted the file — not on every open.
- **No effect at all** on normal reading — page turns, scrolling,
  highlighting — since none of that touches these hooks.

In short: you're trading a small, occasional file-copy cost (on
closing a locked book, or on the rare open where restoration is
needed) for skipping a much larger cost (re-rendering the entire book
from scratch). For the use case this is built for — large books that
are slow to render — that trade is strongly favorable.

## Storage consequences

- Locked books' cache files exist in **two places on disk** at once:
  the live copy in `cr3cache/` (until the cleaner evicts it) and the
  permanent backup in `locked_cache/`. This is deliberate — it's what
  makes restoration possible — but it does mean locking many large
  books will use extra disk space roughly equal to the sum of their
  cache file sizes. Check **Cache status** periodically if you're
  storage-constrained, and use **Clear all locked caches** if needed.
- `locked_cache/` is not managed by KOReader's own cache-size settings,
  so it will not be trimmed automatically. It only shrinks if you
  unlock books or use the clear-all option.

## Known limitations

- **Books are identified by file path**, not file content. If you
  rename or move a locked book, its backup won't be found under the
  new path — hashing the entire file's *content* to identify it was
  considered and rejected, since doing that on every open (for a 30MB+
  file) would itself be slow enough to undercut the whole point of the
  plugin. If you move a locked book, just re-toggle the lock once
  afterward.
- **First render is unchanged.** This plugin cannot speed up the very
  first time a huge book is opened — that initial HTML/CSS parse and
  layout pass is crengine's job, not something a cache can help with
  before it exists. What this plugin fixes is everything *after* that.
- **No file-browser lock icon or folder-wide batch lock** in this
  version. Locking is done per book, from that book's own reading
  menu, after you've opened it at least once.

## File structure

```
lockedcache.koplugin/
├── _meta.lua      # plugin name/description shown in KOReader
├── main.lua       # all logic
└── README.md
```
