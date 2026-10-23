# Vince's Guild Bank Sorter (patched)

An unofficial patched copy of [Vince's Guild Bank Sorter](https://www.curseforge.com/wow/addons/vincesguildbanksorter) v1.0.6 by Vince. All credit for the addon goes to them. This repo only adds the fixes below. See [README.txt](README.txt) for the original description and slash commands (`/vgsort`, `/vgstack`, `/vgreset`).

The first commit (`a0ffc97`) is the unmodified CurseForge release, so `git diff a0ffc97` shows every change.

## Fixes

### The sort no longer locks the whole screen
**What changed:** the "please wait" click blocker that runs during a sort now covers only the guild bank window.

**Why:** it was parented to `UIParent` at DIALOG strata with the mouse enabled. For the minutes a sort can take, it swallowed every click on the screen: camera, chat, minimap, everything. It only needs to stop you grabbing an item or switching tabs mid-sort, so it is now anchored to the bank frame and created only when it is first needed.

### Sort button now works with Baganator
**What changed:** when [Baganator](https://www.curseforge.com/wow/addons/baganator) is installed, a **Sort Tab** button is added to Baganator's guild bank window, left of its Withdraw button. The click blocker attaches to that window too.

**Why:** Baganator hides the Blizzard `GuildBankFrame` and shows its own window. The original button was parented to the Blizzard frame, so it never appeared, even though the sort itself still worked. Baganator's sort-plugin API (`Baganator.API.RegisterContainerSort`) doesn't cover the guild bank, so this hooks `BaganatorSingleViewGuildViewMixin.OnLoad` instead. `## OptionalDeps: Baganator` makes sure Baganator loads first.

### Refuses to sort Baganator's "Everything" view
**What changed:** if Baganator's combined "Everything" tab is selected, `/vgsort`, `/vgstack` and the button print a message asking you to choose a single tab.

**Why:** selecting "Everything" quietly sets the current guild bank tab to tab 1. Without this check a sort would rearrange tab 1 while you were looking at all tabs, which looks like the sort did nothing, or that it hit the wrong tab.

### Smaller fixes
- Removed an unreachable branch in the stack-merge item-ID lookup. `C_Item.GetItemInfoInstant` returns the ID as a number, never a table.
- TOC interface updated for patches 12.1 and 12.1.5 (`120100, 120105`).
