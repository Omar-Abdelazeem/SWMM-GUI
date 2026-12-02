# Intermittent Water Supply Modeling

This document explains the "intermittent water supply" feature added to the SWMM
GUI: what problem it solves, the hydraulic network it builds behind the scenes,
how that network is represented in the `.inp` file and in the GUI's data model,
and the design decisions behind how it was implemented. It is written so that
someone unfamiliar with this feature (but familiar with SWMM in general) can
read it top to bottom and understand how everything fits together.

It is based on two design documents (`Guide_Intermittent_Nodes.pdf` and
`ControlRulesStructure.pdf`) plus the actual implementation in
`Epaswmm5/Uproject.pas`, `Uexport.pas`, `Uimport.pas`, `Fproped.pas`,
`objprops.txt`, `Umap.pas`, `Fmain.pas`, and `UIntermitDisplay.pas`.

---

## 1. The problem

Standard SWMM assumes every junction always has access to as much water as the
network delivers to it. Many real water-distribution/sewer systems, especially
in developing regions, don't work that way: water only arrives intermittently
(a few hours a day, on a schedule, or whenever upstream pressure allows), and
customers store what they can locally (rooftop or ground tanks) and draw from
that storage the rest of the time. There is also unavoidable leakage from the
service connection itself.

SWMM has no native "intermittent demand node" object. Modeling this behavior
requires wiring together a small sub-network of ordinary SWMM objects (a
storage tank, pressure-dependent outlets, and outfalls) around every junction
that needs this behavior. This feature lets a user flip one switch on a
junction and fill in a handful of fields, and the GUI builds and maintains
that sub-network automatically.

---

## 2. The conceptual network

For every junction configured as an intermittent demand node, the GUI
generates the following chain of SWMM objects (reproduced from
`Guide_Intermittent_Nodes.pdf`):

```
                 Leakage Outlet
            ┌───────────────────────┐
            │                       ▼
            │                 Leakage Outfall
            │
 [Junction] ─┴─▶ [Withdrawal Outlet] ─▶ [Storage Tank] ─▶ [Consumption Outlet] ─▶ [Demand Outfall]
```

- **Original Junction** – the real node the user placed on the map and is
  configuring. All intermittent-supply properties are entered here; none of
  the generated objects are edited directly.
- **Withdrawal Outlet** – a pressure-dependent outlet from the junction to the
  storage tank. It models how much water can be pulled from the (intermittent)
  main into the customer's private tank, based on the pressure at the junction.
- **Storage Tank** – the customer's private storage tank.
- **Consumption Outlet** – drains the tank at the customer's actual demand
  rate (and pattern), discharging to a dedicated "demand" outfall. Modeling
  consumption as an outflow to an outfall (rather than as a withdrawal/demand
  directly on the tank) lets SWMM's normal continuity accounting show exactly
  how much was consumed over time.
- **Demand Outfall** – terminates the consumption outlet; represents water
  actually used by the customer.
- **Leakage Outlet** – a second, independent pressure-dependent outlet running
  directly from the junction (not the tank) to its own outfall, modeling
  losses from the service connection itself.
- **Leakage Outfall** – terminates the leakage outlet.

All of this is generated and kept in sync automatically; the user only ever
edits properties on the original junction.

---

## 3. Junction properties

These fields live on the junction's property sheet, grouped under headings
("Pressure Dependent Withdrawal", "Storage Tank", "Consumption", "Leakage",
"Float Valve") the same way the Outlet dialog groups its fields.

| Group | Field | Units | Used by | Meaning |
|---|---|---|---|---|
| — | Intermittent Demand Node | — | toggle | YES/NO — turns the whole feature on/off for this junction. |
| Pressure Dependent Withdrawal | Min Pressure `Hmin` | m | Withdrawal Outlet | Pressure below which no withdrawal occurs (e.g., elevation difference between the main and the tank's feed point). |
| | Exponent `n` | — | Withdrawal Outlet | Exponent of `Withdrawal = C·H^n`. |
| | Desired Pressure `Hdes` | m | Withdrawal Outlet | Pressure at which withdrawal equals the desired rate. |
| | Desired Rate `Qdes` | flow | Withdrawal Outlet | The target withdrawal rate used to size the outlet's coefficient. |
| Storage Tank | Tank Height | m | Storage Tank | Tank's maximum depth (0 disables the tank/network). |
| | Tank Area | m² | Storage Tank | Tank's (constant) surface area. |
| | Initial Depth | m | Storage Tank | Starting water depth in the tank. |
| Consumption | Base Consumption Rate | flow | Consumption Outlet rating curve | The customer's steady demand rate. |
| | Consumption Pattern | — | Consumption Outlet setting | Name of a Time Series that scales consumption over time; pick it from the drop-down, or double-click the field (or press Enter, then Ctrl+Enter) to create or edit the series. Optional; saved as `*` in `[INTERMIT_STORAGE]` when blank so the columns after it stay aligned. |
| Leakage | Leakage Coefficient `A` | varies | Leakage Outlet | Coefficient in `Leakage = A·Q^B`. |
| | Leakage Exponent `B` | — | Leakage Outlet | Exponent in `Leakage = A·Q^B`. |
| Float Valve | Tank Float Valve Height | m | Float-valve control curve | Depth in the tank above which withdrawal is throttled, mimicking a float valve. Default `0.9` (see §5). |

The "Elevation" field used by the storage tank and both outfalls is not a new
field — it's copied from the junction's existing Invert elevation.

---

## 4. How each generated object is built

### Storage Tank
| Property | Value |
|---|---|
| Elevation | junction's invert |
| MaxDepth | Tank Height |
| InitDepth | Initial Depth |
| Shape | `FUNCTIONAL` |
| Coefficients `a1`, `a2` | `0`, `0` |
| Constant `a0` | Tank Area (a functional curve with `a1=a2=0` gives a constant surface area equal to `a0`) |
| Surcharge Depth | `0` |

### Withdrawal Outlet (Junction → Storage Tank)
| Property | Value |
|---|---|
| Type | `FUNCTIONAL/DEPTH` |
| Coefficient `Cw` | `Qdes / sqrt(Hdes - Hmin)` (0 if `Hdes <= Hmin`) |
| Exponent `n` | user input |
| Gated | `YES` |

The coefficient is derived so that the outlet's `Q = Cw·H^n` curve passes
through the desired rate at the desired pressure.

### Consumption Outlet (Storage Tank → Demand Outfall)
| Property | Value |
|---|---|
| Type | `TABULAR/DEPTH` |
| Curve | `_DEMAND_<JuncID>`, a 2-point rating curve: `(0, 0)` and `(0.01, Base Consumption Rate)` |

A near-vertical rating curve like this makes the outlet discharge the
(roughly) constant Base Consumption Rate as soon as there's any depth in the
tank. The outlet's `SETTING` is then driven by the junction's **Consumption
Pattern** time series through a control rule (see §6), which scales that
base rate up/down over time.

**Design note:** v0.5.0-alpha and earlier wrote the withdrawal **Desired Rate**
into this curve instead of the Base Consumption Rate, so tanks drained at the
withdrawal rate. Results for intermittent junctions from those versions are
not comparable with later ones.

### Leakage Outlet (Junction → Leakage Outfall)
| Property | Value |
|---|---|
| Type | `FUNCTIONAL/DEPTH` |
| Coefficient | Leakage Coefficient `A` |
| Exponent | Leakage Exponent `B` |
| Gated | `YES` |

### Both Outfalls (Demand and Leakage)
| Property | Value |
|---|---|
| Elevation | junction's invert |
| Type | `FREE` |
| Gated | `NO` |

---

## 5. Float-valve throttling (`ControlRulesStructure.pdf`)

Real tanks have a float valve: once the tank is nearly full, inflow throttles
down to a trickle rather than stopping abruptly. This is reproduced with a
control rule plus a purpose-built control curve, both regenerated from the
junction's properties (see §8.2 for when):

```
RULE _IS_Ctrl_<JuncID>
IF NODE <StorageTankID> DEPTH >= <FloatValveHeight>
THEN OUTLET <WithdrawalOutletID> SETTING = CURVE <ControlCurveID>
```

The curve `_CTRL_<JuncID>` (type `CONTROL`) ramps the outlet's setting
from effectively "fully open" down to `0` as tank depth rises from the float
valve height to the tank's max height:

```
y = tanh( 5 · (Htank − x) / (Htank − Hfloat) )²
```

sampled at 25 equal steps between `Hfloat` and `Htank`. If the tank's height
is not greater than the float valve height, no curve/rule is generated for
that junction (there's no room to throttle).

**Design note:** the original implementation hardcoded the float valve height
as a single constant (`0.9`) shared by every intermittent junction, regardless
of its tank height or the project's unit system. This was changed to a real
per-junction property (**Tank Float Valve Height**, default `0.9`) so projects
using feet, or tanks shorter than 0.9, aren't silently left without any
throttling behavior.

---

## 6. Consumption pattern switching

If a junction has a **Consumption Pattern** set, a second rule combines all
such junctions into one block:

```
RULE _IS_Patterns
IF SIMULATION TIME > 0
THEN OUTLET <ConsumptionOutlet_1> SETTING = TIMESERIES <Pattern_1>
AND OUTLET <ConsumptionOutlet_2> SETTING = TIMESERIES <Pattern_2>
...
```

This scales each consumption outlet's rating-curve output by its own pattern
over the course of the simulation. Junctions with a blank pattern are left out
of the rule, so their consumption stays at the Base Consumption Rate.

The pattern must name a time series that exists in the project, otherwise
SWMM stops the run with an undefined-object error. The property editor helps
with this: the field lists the project's time series, double-clicking it opens
the Time Series editor (creating the series if needed), and renaming a time
series updates every junction that uses it (`Uupdate.UpdateTseriesName`).
Deleting a time series clears the Consumption Pattern of every junction that
used it (`Uupdate.RemoveName` → `UpdateJunctionPatternName`), so those
junctions fall back to constant consumption at the Base Consumption Rate, and
the generated rules are rebuilt straight away. (Other references to a deleted
time series, e.g. from rain gauges or outfalls, are kept as in standard
SWMM.)

---

## 7. Naming convention

All generated object IDs are the prefix below followed by the parent
junction's full ID (SWMM IDs have no length limit), so every junction gets
its own names. (v0.6.0-alpha and earlier cut names longer than 16 characters
down to the first 12–13 characters of the junction ID, so two intermittent
junctions with long IDs that start the same way silently shared one tank,
its outfalls, outlets and curves. Shortened names in files from those
versions still carry the reserved prefixes, so they are dropped on open and
rebuilt with full names.) These names are
built in exactly one place in the code, `UIntermitDisplay.BuildIntermitIDs` /
`BuildIntermitCurveIDs`, so every part of the system (object creation, the
control rules, and the curves) refers to the same names:

| Object | Prefix |
|---|---|
| Storage tank | `_IS_ST_` |
| Demand outfall | `_Outfall_` |
| Leakage outfall | `_L_Outfall_` |
| Withdrawal outlet | `W_OUTLET_` |
| Leakage outlet | `_L_OUTLET_` |
| Consumption outlet | `_C_OUTLET_` |
| Consumption rating curve | `_DEMAND_` |
| Float-valve control curve | `_CTRL_` |
| Float-valve control rule | `RULE _IS_Ctrl_` |
| Consumption pattern rule | `RULE _IS_Patterns` |

These prefixes are also how the GUI recognizes a generated object after the
fact (`IsIntermitGeneratedID` for nodes and outlets, `IsIntermitCurveID`
and `IsIntermitRuleID` for curves and rules), and how `Uimport.pas` knows to skip reading
the generated nodes, outlets and curves back in as independent,
user-editable objects when a saved project is reopened (see next section).
Generated control rules are removed from the user's rules right after the
file is read (`UIntermitDisplay.RemoveImportedIntermitItems`) and rebuilt into
a separate list (`Project.GeneratedRules`, see §8.4), so they never mix with
the user's rules in the Control Rules editor. Only these reserved names are
treated as generated, so
user curves and rules with similar names (e.g. `ControlPumpCurve`) are kept.

**Design note:** v0.5.0-alpha and earlier named the float-valve curve
`Control<JuncID>Curve` (shortened to `Control` + the first 6 characters of the
junction ID, so two junctions could share a curve) and the rules
`RULE Control<JuncID>` and `RULE Patterns`. The exporter then dropped *any*
curve or rule with those patterns, including user-created ones. When a file
from those versions is opened, an old `RULE Control<JuncID>` (for an
intermittent junction) or `RULE Patterns` is removed only if it refers to a
generated storage tank (`_IS_ST_…`) or consumption outlet (`_C_OUTLET_…`),
together with the `Control…Curve` that removed rule used. They are rebuilt
with the new names on the next save. User rules and curves that merely share
those old names are kept.

The reserved prefixes cannot be used for the user's own objects. The
Property Editor refuses a node or link name that starts with one of the
object prefixes above, in any letter case (the GUI matches IDs without
regard to case), with
*"<name> starts with a prefix reserved for generated Intermittent Supply
objects."* (`UIntermitDisplay.IsReservedObjectID`). Without this, the sync
would treat the renamed object as generated and remove it on the next save.
The Curve Editor refuses a curve name with a reserved prefix (`_DEMAND_`,
`_CTRL_`). A user rule named `_IS_...` is treated as generated and is not
saved.

---

## 8. Architecture: two generations

### 8.1 Original design — text injected at export time

The first implementation treated the generated network purely as text:
`Uexport.pas` had three functions (`ExportIntermitStorage`,
`ExportIntermitOutfalls`, `ExportIntermitOutlets`) that looped over all
junctions and appended `[STORAGE]`/`[OUTFALLS]`/`[OUTLETS]` lines directly into
the exported `.inp` stream — **without ever creating corresponding objects in
the GUI's in-memory project model** (`Project.Lists[...]`). A matching pair of
functions (`ExportIntermitCurves`, `ExportControlCurves`) generated the rating
curve and control curve the same way.

This was intentionally regenerate-only: `Uimport.pas` explicitly **skips**
re-reading any object whose ID matches one of the prefixes above, so opening a
saved project never clutters the editable object lists with these generated
nodes — they get rebuilt fresh from the junction's properties on export.

This worked for running simulations, but it had two consequences:

1. **No results could be displayed for the generated network.** Nothing in
   the GUI's map, time-series picker, or results tables could reference an
   object that never existed outside the exported text — there was only a
   cosmetic, non-interactive schematic overlay (`DrawIntermitStorOverlay`,
   drawn in pixel space, toggled by **View ▸ Intermittent Nodes**) showing
   where the network *would* be, with no data behind it.
2. **A real node/link index-ordering bug.** SWMM assigns each node/link's
   internal result index by the order objects appear while scanning the
   `.inp` file. Because the synthetic `[OUTFALLS]`/`[STORAGE]`/`[OUTLETS]`
   blocks were written **before** the real ones of the same type
   (`ExportIntermitOutfalls` then `ExportOutfalls`, etc.), the engine's
   internal indices for any genuine user-created Outfall/Storage/Outlet were
   shifted by however many synthetic objects preceded them. The GUI's own
   index bookkeeping (`Uoutput.SetupResultsArrays`) assumes a real object's
   position in `Project.Lists[Type]` matches the engine's index, so any
   project that had both an intermittent junction *and* a real outfall/storage
   /outlet would show results for the wrong node.

### 8.2 Current design — materialized, synced objects

The generated network is now built as real `TNode`/`TLink` objects, added to
`Project.Lists[STORAGE/OUTFALL/OUTLET]`, by a new routine:

```pascal
procedure UIntermitDisplay.SyncIntermitObjects;
```

For every junction that is currently "live" (see §8.3), it creates-or-updates
the storage tank, both outfalls, and all three outlets, populating their
`Data[]` fields exactly as described in §4, plus the consumption rating curve
and float-valve control curve (`SyncJunctionCurves`, added to
`Project.Lists[RATINGCURVE/CONTROLCURVE]` and written by the normal
`ExportCurves`), and gives them real map
coordinates (a small "V" beside the junction, sized and aimed from its
neighbours and links — see §8.5). It also removes any previously generated objects that no
longer apply (junction deleted, renamed, or no longer intermittent).

**When it runs.** The full sync runs on open, before every save/run, and when
View ▸ Intermittent Nodes is turned on. Editing also updates the generated
objects straight away, without a save:

| Action | Update |
|---|---|
| Change a junction property in the Property Editor (including X/Y) | `SyncIntermitJunction` rebuilds (or removes) only that junction's objects and curves, then rebuilds the generated control rules (the pattern rule covers all junctions) |
| Drag a junction on the map (on mouse release) | same, for the dragged junction |
| Rename a junction, delete one, or group-delete nodes | full `SyncIntermitObjects` (objects, curves and rules; also removes objects left under the old name) |

The map is redrawn afterwards if View ▸ Intermittent Nodes is on (edits,
drags, renames and deletes go through `RefreshIntermitAfterJunctionEdit` /
`RefreshIntermitAfterNetworkEdit`; group-delete redraws the map itself).
The single-junction update is cheap (a few name lookups plus the layout
of one junction, milliseconds even on a large network; the map redraw
usually costs more), so it runs after every edit. The full sync looks up
every junction's objects
by name, so it can take noticeably longer on a large network with many
intermittent junctions; it is kept for saving, opening and one-off actions.
Its "still wanted" name lists are sorted, which speeds up the clean-up
step.

Because these are now ordinary project objects:

- `Uexport.ExportStorage` / `ExportOutfalls` / `ExportOutlets` write them out
  automatically, in `Project.Lists` order, like any other object — so the
  three old `ExportIntermit*` text-injector functions, and the "don't write
  the section header twice" workarounds in the plain exporters, were removed
  entirely. This also **fixes the index-ordering bug** from §8.1: there is no
  longer a reason for synthetic objects to appear before real ones in the
  file, since both now come from the same `Project.Lists` iteration.
- `Umap.pas`'s existing node/link drawing loops (`DrawNodes`, `DrawLinks`)
  draw them with their real simulation-result colors automatically — no new
  rendering code needed. The old `DrawIntermitStorOverlay` schematic is no
  longer called (kept, unused, for reference).
- The object browser tree and results tables — anything that walks
  `Project.Lists` — can display them like any other node or link. The
  user's own objects cannot reference them (§8.4).

`SyncIntermitObjects` is called:

- At the start of `Uexport.ExportProject` (covers both **Save** and **Run**,
  since both funnel through this one function).
- Right after a project finishes loading (`Fmain.ReadInpFile`), so results and
  the map reflect a project's intermittent junctions immediately on open,
  without requiring a fresh run.
- When the user turns on **View ▸ Intermittent Nodes**, so the display is
  refreshed on demand.
- After a junction is renamed or deleted, or nodes are group-deleted (§8.2).

Nothing changed about how projects are saved or reopened: `Uimport.pas` still
skips reading these objects back in by name (§7), so a saved `.inp` round-trips
exactly as before — the generated network is rebuilt fresh by
`SyncIntermitObjects` the next time it's needed.

### 8.3 What makes a junction "live"

Two independent checks existed previously and were not always applied
together: whether the **Intermittent Demand Node** toggle was `YES`, and
whether the tank fields were non-zero. The old `[STORAGE]`/`[OUTFALLS]`/
`[OUTLETS]` writers only checked tank size, while the curve/control-rule
writers also checked the toggle. That meant a junction with the toggle
switched back to `NO` but tank values still populated from a previous edit
would keep generating the hydraulic network (storage tank, outlets) while no
longer generating the rating curve or control rule it depends on — producing
an outlet that references an undefined curve.

This is now expressed as one predicate, used by `SyncIntermitObjects` to
decide which junctions get a generated network, curves and control rules
(`BuildGeneratedRules`; the float-valve rule and control curve additionally
need the tank to be taller than the float valve).

```pascal
function JunctionIsIntermittent(N: TNode): Boolean;
begin
  Result := SameText(Trim(N.Data[JUNCTION_INTERMITTENT_TOGGLE_INDEX]), 'YES')
            and JunctionHasIntermitStorage(N);
end;
```

### 8.4 Generated objects are read-only and cannot be deleted directly

Since the junction's properties are the real source of truth and the
generated network is just their "compiled" form (§8.2), a user editing or
deleting a generated object directly would be misleading — any such change
would simply be overwritten (or recreated) the next time they are synced
(§8.2). To make that clear instead of surprising, the following guards were added:

- **Property Editor**: `PropEdit.TPropEdit` gained a `ReadOnlyOverride`
  property that forces every row read-only (visually and behaviorally)
  regardless of its own per-field style. `Uedit.EditNode`/`EditLink` set it
  whenever the selected Storage/Outfall/Outlet's ID matches
  `UIntermitDisplay.IsIntermitGeneratedID`, so a generated object's properties
  can still be inspected but never edited (including its name and
  coordinates).
- **Curve Editor**: the generated curves are listed under Curves ▸ Rating
  Curves / Control Curves like any other curve. `Uedit.EditCurve` opens them
  with `TCurveDataForm.SetReadOnly`: the title says *(read-only)*, the name,
  description and data grid (`TGridEditFrame.ReadOnly`) can't be edited, Load
  is disabled and OK is replaced by Close; View (plot) and Save still work.
  The description reads "Generated from junction <J> (Intermittent Supply)".
- **Control Rules**: every sync rebuilds the generated rules
  (`UIntermitDisplay.BuildGeneratedRules`) into `Project.GeneratedRules`,
  kept apart from the user's `Project.ControlRules`.
  `TProject.GetControlRuleNames` lists the user's rules first, then the
  generated ones, under Hydraulics ▸ Controls. `Uedit.EditControls` opens a
  generated rule (reserved `_IS_` name) by rebuilding the generated rules
  (so they are current even if, say, a time series was just renamed) and
  calling `TControlsForm.ShowGeneratedRules`: the editor shows only the generated
  rules, read-only and greyed, titled *Generated Control Rules
  (read-only)*, with a status-bar note to edit the junctions instead, and
  only a Close button. Opening one of the user's rules shows only the user's
  rules, editable as before. `Uexport.ExportControls` writes the user's
  rules, then the generated ones.
- **Deletion**: `Ubrowser.BrowserDeleteObject` (the single routine behind both
  the Browser's Delete button and the map's Delete key) now checks the same
  predicate (and `IsIntermitCurveID` for curves) first and, if the selected
  object is generated, shows an
  explanatory message and refuses to delete it — pointing the user back to
  the junction's "Intermittent Demand Node" toggle / tank size instead.
- **Not offered to the user's own objects**: a generated object is rebuilt,
  moved or removed whenever its junction changes, so a user object that
  pointed to one would be left referring to something that may vanish.
  The curve drop-downs (an outlet's Curve, a Street Inlet's capture curve and
  an LID drain's control curve) list only the user's curves
  (`UIntermitDisplay.UserItemNames`). A generated name typed in by hand is
  refused with *"<name> is generated for Intermittent Supply and cannot be
  used here."*: in an outlet's Curve or a divider's Diverted Link
  (`Uvalidate`), a link's Inlet/Outlet Node or a subcatchment's Outlet
  (`Uupdate.UpdateLinkNode` / `UpdateSubcatchOutlet`), and in the Street
  Inlet and LID Control dialogs. When View ▸ Intermittent Nodes is on, clicking a generated
  node with a link tool neither starts nor ends a link (`TMapForm.BeginLinking`
  / `EndLinking`). Read-only uses such as graphs, profiles, tables, reports
  and Find still include generated objects, so tank levels and flows can be
  viewed.
- **Map right-click menu**: for a generated node or link,
  `TMapForm.PopupMenu1Popup` hides Convert To and Reverse and disables Paste.
  Converting one would leave a stray object with a reserved name next to the
  rebuilt one (a duplicate ID that stops the run), and pasted properties or a
  reversed direction would be overwritten by the next sync anyway.
- **Reserved names**: the user's own nodes and links can't be renamed with a
  generated-object prefix (§7).

### 8.5 Placement of the generated objects

Since the generated nodes need real map coordinates (not just pixel offsets),
`SyncIntermitObjects` lays them out around each junction in a compact "V"
(60° opening) with its point at the junction (shown pointing north; the
direction varies):

```
        D
         \          D = demand outfall, T = storage tank,
          T   L     L = leakage outfall
           \ /
  ----------J----------  (the junction's own pipes)
```

- **Same shape everywhere.** One arm is always junction → tank → demand
  outfall, the other (clockwise from it) always the leakage outfall, so the
  cluster is recognisable without reading IDs. Only its size and direction
  change.
- **Direction** (`OpenDirection`): the V points into the middle of the
  widest empty angle between the junction's own links (each link's direction
  is taken towards its first bend point next to the junction, else its other
  node; generated outlets are ignored, as are links that loop back to the
  junction or whose far end or bend point has no coordinates or sits exactly
  on the junction). A junction at the end of a pipe points straight away
  from it; a junction with no links points east. If even the widest gap is
  narrower than the V (a junction with six or more links), the arms can
  lie on or past the pipes.
- **Size** (`LocalSpacing`): one arm step is 35% of the distance to the
  junction's nearest other node (generated nodes, and nodes at exactly the
  junction's position, excluded). The tank and leakage outfall sit one step
  out and the demand outfall two steps out (70% of the way to the nearest
  node), so the parts are easy to tell apart at normal zoom. Because each V
  points away from its own pipes, neighbouring clusters rarely meet; two
  junctions very close together still get small clusters. The size and
  opening are the constants `LAYOUT_NEIGHBOUR_FRACTION` and
  `LAYOUT_HALF_ANGLE`.

A junction's layout is recomputed when it is edited or dragged, and every
junction's on open, save/run, and when View ▸ Intermittent Nodes is turned
on (see §8.2). The layout also depends on neighbouring nodes and pipes, so
after adding a pipe or moving a *neighbouring* node a cluster can be briefly
out of date until the next save.

If the junction itself has no coordinates yet, its generated objects are
left unplaced too (consistent with how any other node with missing
coordinates is treated elsewhere in the GUI).

A junction with no placed neighbours (e.g. the only junction in a new
project) has no distance to measure, so its step falls back to a
project-wide estimate (`GetIntermitSpacing`), chosen with a fallback chain
because a single heuristic breaks down in different common situations:

1. **Spread of the project's junctions** - if at least two are placed far
   enough apart to measure a real extent, use 6% of their bounding-box
   diagonal. This scales naturally with the size of the network.
2. **Average conduit length** - a small or brand-new project (e.g. a single
   test junction with no other nodes placed) has no meaningful spread to
   measure in step 1. If the project has any conduits, their average length
   is a good proxy for "what a normal distance looks like here" and is used
   instead (30% of it).
3. **Fixed fallback** (`50` world units) - only used if neither of the above
   is available. Deliberately *not* based on the raw magnitude of the
   junction's X/Y coordinates - projected coordinate systems (State Plane,
   UTM, etc.) commonly use large false-easting/northing offsets unrelated to
   the actual size of the network, which would otherwise produce a wildly
   oversized (or tiny) gap depending on the project's location on Earth.

### 8.6 Visually marking generated objects

To make it obvious at a glance which map objects were generated rather than
drawn by the user, `Umap.TMap.DrawObject` gives the storage tank, outfalls,
and outlets a distinct outline color (`clFuchsia`) - but **only while no
results variable is currently selected** for node/link color-coding. As soon
as the user picks a variable to color by (e.g. Node ▸ Depth), normal
legend-based result coloring takes over completely for these objects too, the
same as for any other node/link - so the marking never hides actual
simulation results, it only helps distinguish "what is this, structurally"
while just browsing the network.

---

## 9. Where things live in the code

| File | Role |
|---|---|
| `Uproject.pas` | `JUNCTION_INTERMIT_*` property indices; `MAXNODEPROPS`. |
| `objprops.txt` | Default values, property-grid field definitions, hints, and units for the junction's intermittent-supply fields. |
| `Fproped.pas` | Enables/disables the intermittent fields in the property grid based on the toggle; opens the Time Series editor from the Consumption Pattern field and refreshes its list. |
| `Uedit.pas` | Fills the Consumption Pattern drop-down with the project's time series when a junction is selected. |
| `Uupdate.pas` | Updates junction Consumption Patterns when a time series is renamed, and clears them when it is deleted. |
| `Dcurve.pas` / `GridEdit.pas` | `SetReadOnly` / `ReadOnly`: view-only Curve Editor for the generated curves; the editor rejects reserved `_DEMAND_` / `_CTRL_` names for user curves. |
| `Dcontrol.pas` / `Uproject.pas` | `ShowGeneratedRules`: read-only Control Rules editor for the generated rules; `TProject.GeneratedRules` and `GetControlRuleNames` (user rules, then generated). |
| `UIntermitDisplay.pas` | Canonical ID builders and reserved name prefixes for generated objects, curves and rules; qualifying predicate; `SyncIntermitObjects` (object materialization/pruning, map layout via `LocalSpacing` / `OpenDirection`); `SyncIntermitJunction` and the `RefreshIntermitAfter...` helpers (live update after edits); `RemoveImportedIntermitItems` (drops generated and legacy curves/rules after a file is read). |
| `Uexport.pas` | Writes the `.inp` file; calls `SyncIntermitObjects` (which now also builds the consumption rating and float-valve control curves, written by the normal `ExportCurves`, and the generated control rules, written after the user's rules by `ExportControls`); persists the custom round-trip `[INTERMIT_STORAGE]` section. |
| `Uimport.pas` | Skips re-reading generated objects and curves by name prefix; calls `RemoveImportedIntermitItems` after reading; reads back the custom `[INTERMIT_STORAGE]` section into the junction's properties. |
| `Uedit.pas` / `Fproped.pas` / `Dinlet.pas` / `Dlid.pas` / `Uvalidate.pas` / `Uupdate.pas` / `Fmap.pas` | Keep generated objects and curves out of the user's own objects (§8.4): curve drop-downs use `UIntermitDisplay.UserItemNames`; typed generated names and map links to generated nodes are refused; `Uvalidate` refuses renaming a node or link with a reserved prefix (`IsReservedObjectID`); `Fmap` hides Convert To, Reverse and Paste for generated objects. |
| `Umap.pas` / `Fmap.pas` | Draws the generated objects like any other node/link; hides them when the View option is off (and `Fmap` then ignores them for hover, click and highlight); retired `DrawIntermitStorOverlay`. |
| `Fmain.pas` | Hooks `SyncIntermitObjects` into project-open and the **View ▸ Intermittent Nodes** toggle. |
| `Uvalidate.pas` / `Fmap.pas` / `Ubrowser.pas` / `Dgrpdel.pas` | Live update after a junction is edited, dragged, renamed or deleted (§8.2); `Ubrowser` also refuses to delete generated objects and curves. |

---

## 10. Using it in the GUI

1. Select a junction, set **Intermittent Demand Node** to `YES`.
2. Fill in the Pressure Dependent Withdrawal, Storage Tank, Consumption, and
   Leakage fields (and Tank Float Valve Height if the default of `0.9` isn't
   appropriate for the tank's height or the project's units). For a
   Consumption Pattern, pick a time series from the drop-down, or double-click
   the field to create one; leave it blank for constant consumption.
3. Turn on **View ▸ Intermittent Nodes** to see the generated storage tank,
   outfalls, and outlets appear on the map near the junction.
4. Run the simulation (or just save the project) — this regenerates the
   network from the current property values.
5. After a run, the generated objects behave like any other SWMM object:
   select them on the map or in the browser tree to color-code or plot their
   results (tank depth, withdrawal/leakage/consumption flow, outfall inflow)
   using the normal SWMM results tools.

---

## 11. Known limitations / possible follow-ups

- The generated objects also appear in the Browser lists, node/link counts,
  and any other UI that walks `Project.Lists`. Only the **map** respects the
  View ▸ Intermittent Nodes toggle: when it is off they are not drawn, not
  found under the mouse (hover, click, linking; link tools also ignore them
  when it is on, §8.4), not highlighted when picked
  from the Browser, and their vertices can't be edited
  (`TMapForm.IsHiddenIntermitObject`, used by `FindNode`, `FindLink`,
  `HiliteOn`, `ChangeHiliteObject`, `BeginVertexing` and `RedrawMap`). This
  is intentional: the Browser still lists them so they can be inspected.
  Fence group-delete (`Dgrpdel`) always skips generated nodes, like the
  Browser's Delete.
- Dragging a junction moves its generated objects only when the mouse is
  released, not while dragging. Moving a junction by dragging it from the
  Browser onto the map, pasting junction properties, or editing a
  neighbouring node or pipe does not update them until the next save/run.
- The "skip the tank entirely for a junction with no tank size" mode described
  in `Guide_Intermittent_Nodes.pdf` (explicitly called out there as lowest
  priority / not required for a first version) is still not implemented:
  today, a junction with the toggle on but all three tank fields at `0`
  generates no network at all.
- Projects saved by v0.4.0-alpha or earlier with a blank Consumption Pattern
  load with shifted values: the pattern takes the old Leakage Coefficient,
  the Leakage Coefficient takes the old Leakage Exponent, the Leakage Exponent
  takes the old Float Valve Height, and the Float Valve Height resets to
  `0.9`. Clear the pattern and re-enter those values once, then save.
