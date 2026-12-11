# Review checklist

Each entry: what in a diff triggers it, what to check, and the change behind it.

## Reading a file another process writes on its own schedule

- **Trigger:** code that reads a file written by a hook, daemon, or script outside CodexBar, such as
  `~/.config/magpie/pace-cap/limits.json`.
- **Check:** each value in the file says until when it holds, and the reader drops values past that time. The
  writer may not run for hours, so the file's last contents must not be drawn as current.
- **Behind it:** 84f6f73fd. pace-cap runs only while requests pass through magpie; after a quiet night an
  account's renewed week was drawn against the previous day's 98% allowance.
