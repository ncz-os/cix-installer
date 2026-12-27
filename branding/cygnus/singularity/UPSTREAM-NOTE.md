# Singularity theme priority: what Cygnus can and cannot set today

**Status:** fixed upstream in libsingularity `e8c3310` (2026-11-24): user
themes load at `PRIORITY_USER + 3` and `+ 4`, above the base. The NCZ patch
`0002-user-theme-loads-above-base.patch` was retired with the pin that contains
it (see `assets/singularity/patches/README.md`). The text below describes
libsingularity before that commit; any pin older than it needs the patch again,
and `branding/cygnus/tests/test_cygnus_singularity.py` fails on such a pin.

## What upstream documents

`singularity-themes/themes/SingularityExample/singularity/style.css` says a
theme's `style.css` "is loaded above the built-in libsingularity base, so any
rule here overrides the default Singularity look".

## What the code does

`libsingularity/src/style/style_manager.vala`:

| Provider | GTK priority |
|---|---|
| Base palette + structure + accent (`style.css`, `style.dark.css` / `style.light.css`, accent block): one provider | `GTK_STYLE_PROVIDER_PRIORITY_USER` (800) |
| Switch/toggle accent overrides | `USER + 1` (801) |
| Recolor provider | `USER + 2` (802) |
| User theme `singularity/style.css` | `APPLICATION + 5` (605) |
| User theme `style-dark.css` / `style-light.css` | `APPLICATION + 6` (606) |

In GTK, a provider with a higher priority wins regardless of selector
specificity, and a named color resolves from the highest-priority provider
that defines it. So a user theme:

- **can** add properties the base leaves unset, and can use its own named colors (`@cygnus_cyan`),
- **can** follow the user's accent through `@accent_color`,
- **cannot** override a base named color (`@window_bg`, `@surface_bg`, `@text_color`, ...) or any property the base already sets.

## What this means for Cygnus

| Cygnus element | Works today? |
|---|---|
| Magenta accent: `accent-color='custom'`, `custom-accent-color='#D6208C'` (gschema override) | Yes. This is the setting path upstream supports. |
| Cyan focus ring, cyan links, magenta-to-cyan progress, selection tint (theme rules using `cygnus_*` names) | Yes, where the base does not already set the same property |
| Violet-black surfaces (`window_bg`, `surface_*`, `panel_bg`, ...) redefined in `style-dark.css` | **No**, until the theme loads above the base |

## Fix (proposed upstream to Mirko; not filed by this task; carried as NCZ overlay)

Load the user theme providers above the base, as the template already
documents: `PRIORITY_USER + 3` for `style.css` and `PRIORITY_USER + 4` for the
variant, so a theme can also override the accent providers only where it
chooses to. This is a small, general fix that matches what the template
promises, and it is not NCZ-specific. Following the contribution rules it
should be proposed upstream first; until it is filed/merged, NCZ carries it as
`assets/singularity/patches/libsingularity/0002-user-theme-loads-above-base.patch`
(see the patch README entry, which deliberately has no `Upstream PR:` link so
`singularity-patch-reconcile.py` will not auto-retire it).
