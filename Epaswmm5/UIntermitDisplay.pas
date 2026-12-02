unit UIntermitDisplay;

interface

uses
  SysUtils, Classes, Math, Uproject, Uglobals, Uutils;

const
  // Default float valve height used when a junction has none set
  // (mirrors the default placed in JunctionDefaultData in objprops.txt).
  DEFAULT_FLOAT_VALVE_HT = 0.9;

  // Reserved name prefixes for the generated curves and control rules.
  // Only items with these prefixes are treated as generated, so user curves
  // and rules with similar names (e.g. 'ControlPumpCurve') are left alone.
  RATING_CURVE_PREFIX  = '_DEMAND_';
  CONTROL_CURVE_PREFIX = '_CTRL_';
  RULE_PREFIX          = '_IS_';
  FLOAT_VALVE_RULE_PREFIX = RULE_PREFIX + 'Ctrl_';
  PATTERN_RULE_ID      = RULE_PREFIX + 'Patterns';

  // Shown (after the name) when a generated object is typed where only the
  // user's own objects belong, e.g. a pipe end node or an outlet curve.
  MSG_GENERATED_NAME =
    ' is generated for Intermittent Supply and cannot be used here.';

  // Shown (after the name) when the user renames a node or link with one of
  // the generated-object prefixes.
  MSG_RESERVED_NAME =
    ' starts with a prefix reserved for generated Intermittent Supply objects.';

procedure BuildIntermitIDs(const JuncID: String;
  out StorageID, OutfallID, LkOutfallID, WOutletID, LOutletID, COutletID: String);

procedure BuildIntermitCurveIDs(const JuncID: String;
  out RatingCurveID, ControlCurveID: String);

function BuildFloatValveRuleID(const JuncID: String): String;

function IsIntermitCurveID(const ID: String): Boolean;
function IsIntermitRuleID(const RuleID: String): Boolean;
function GetRuleID(const Line: String): String;
function RuleBlockEnd(Rules: TStrings; const Start: Integer): Integer;

procedure RemoveImportedIntermitItems;

function JunctionHasIntermitStorage(N: TNode): Boolean;
function JunctionIsIntermittent(N: TNode): Boolean;
function IsIntermitGeneratedID(const ID: String): Boolean;
function IsReservedObjectID(const ID: String): Boolean;
function UserItemNames(const ObjType: Integer): String;

procedure SyncIntermitObjects;
function  SyncIntermitJunction(N: TNode): Boolean;
procedure BuildGeneratedRules(Rules: TStrings);
procedure RefreshIntermitAfterJunctionEdit(N: TNode);
procedure RefreshIntermitAfterNetworkEdit;

implementation

uses
  StrUtils, Uvertex, Ubrowser, Fmap;

// ---------------------------------------------------------------------------
// ID builder
// Naming conventions (Uimport.pas skips these prefixes when reading):
//   Storage     : '_IS_ST_'     + JuncID
//   Outfall     : '_Outfall_'   + JuncID
//   LkOutfall   : '_L_Outfall_' + JuncID
//   WOutlet     : 'W_OUTLET_'   + JuncID
//   LOutlet     : '_L_OUTLET_'  + JuncID
//   COutlet     : '_C_OUTLET_'  + JuncID
// The full junction ID is always kept (SWMM IDs have no length limit), so
// every junction gets its own names - earlier versions cut long IDs to 16
// characters, which let two junctions share generated objects.
// This function is the single source of truth for these names.
// ---------------------------------------------------------------------------
procedure BuildIntermitIDs(const JuncID: String;
  out StorageID, OutfallID, LkOutfallID, WOutletID, LOutletID, COutletID: String);
begin
  StorageID   := '_IS_ST_'     + JuncID;
  OutfallID   := '_Outfall_'   + JuncID;
  LkOutfallID := '_L_Outfall_' + JuncID;
  WOutletID   := 'W_OUTLET_'   + JuncID;
  LOutletID   := '_L_OUTLET_'  + JuncID;
  COutletID   := '_C_OUTLET_'  + JuncID;
end;

// ---------------------------------------------------------------------------
// Builds the names of the two synthetic curves associated with a demand
// junction: the consumption outlet's rating curve and the withdrawal
// outlet's float-valve control curve. Used by SyncJunctionCurves (which
// creates the curves) and the float-valve control rule in Uexport.
// ---------------------------------------------------------------------------
procedure BuildIntermitCurveIDs(const JuncID: String;
  out RatingCurveID, ControlCurveID: String);
begin
  RatingCurveID  := RATING_CURVE_PREFIX  + JuncID;
  ControlCurveID := CONTROL_CURVE_PREFIX + JuncID;
end;

// ---------------------------------------------------------------------------
// Name of the float-valve control rule generated for a demand junction.
// (The consumption pattern rule shared by all junctions is PATTERN_RULE_ID.)
// ---------------------------------------------------------------------------
function BuildFloatValveRuleID(const JuncID: String): String;
begin
  Result := FLOAT_VALVE_RULE_PREFIX + JuncID;
end;

// ---------------------------------------------------------------------------
// True if ID is reserved for a generated rating or float-valve curve.
// ---------------------------------------------------------------------------
function IsIntermitCurveID(const ID: String): Boolean;
begin
  Result := StartsText(RATING_CURVE_PREFIX, ID) or
            StartsText(CONTROL_CURVE_PREFIX, ID);
end;

// ---------------------------------------------------------------------------
// True if RuleID (the name after the RULE keyword) is reserved for a
// generated control rule.
// ---------------------------------------------------------------------------
function IsIntermitRuleID(const RuleID: String): Boolean;
begin
  Result := StartsText(RULE_PREFIX, RuleID);
end;

// ---------------------------------------------------------------------------
// Returns the rule name if Line is a 'RULE <name>' line, otherwise ''.
// ---------------------------------------------------------------------------
function GetRuleID(const Line: String): String;
var
  S: String;
  P: Integer;
begin
  Result := '';
  S := Trim(Line);
  if StartsText('RULE ', S) or StartsText('RULE'#9, S) then
  begin
    S := Copy(S, 5, MaxInt);
    P := Pos(';', S);                 // ignore a trailing comment
    if P > 0 then S := Copy(S, 1, P - 1);
    Result := Trim(S);
  end;
end;

// ---------------------------------------------------------------------------
// Returns the index just past the rule block that starts at line Start of
// Rules: the next RULE line, the next comment line (so a comment written
// above the following rule is kept), or the end of the list.
// ---------------------------------------------------------------------------
function RuleBlockEnd(Rules: TStrings; const Start: Integer): Integer;
begin
  Result := Start + 1;
  while (Result < Rules.Count) and (GetRuleID(Rules[Result]) = '') and
        not StartsText(';', Trim(Rules[Result])) do
    Inc(Result);
end;

// ---------------------------------------------------------------------------
// True if any line of Rules[Start..Stop-1] refers to the generated storage
// tank or consumption outlet - i.e. the rule was written by this program.
// ---------------------------------------------------------------------------
function BlockRefersToGenerated(Rules: TStrings; const Start, Stop: Integer): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := Start to Stop - 1 do
    if ContainsText(Rules[I], '_IS_ST_') or
       ContainsText(Rules[I], '_C_OUTLET_') then Exit(True);
end;

// ---------------------------------------------------------------------------
// Called after a project file is read. The generated curves and rules are
// rebuilt from the junctions on every export, so any copies read from the
// file are removed here to keep them out of the user's editable curves and
// Control Rules editor:
//  - rules with the reserved RULE_PREFIX name;
//  - items written by versions before the reserved names existed:
//    'RULE Control<J>' (for each intermittent junction J) and
//    'RULE Patterns', but only if the rule refers to a generated tank or
//    consumption outlet, plus the 'Control<J>Curve' used by a removed rule.
//    User rules/curves that merely share those names are kept.
// '_DEMAND_' and '_CTRL_' curves are already skipped by Uimport.
// ---------------------------------------------------------------------------
procedure RemoveImportedIntermitItems;
var
  I, J, K       : Integer;
  N             : TNode;
  JuncID        : String;
  CurveID       : String;
  RuleID        : String;
  LegacyRules   : TStringList;   // legacy rule name = its legacy curve name
  LegacyCurves  : TStringList;   // legacy curves used by removed rules
begin
  LegacyRules  := TStringList.Create;   // name lookups are case-insensitive
  LegacyCurves := TStringList.Create;
  try
    with Project.Lists[JUNCTION] do
      for I := 0 to Count - 1 do
      begin
        N := TNode(Objects[I]);
        if not SameText(Trim(N.Data[JUNCTION_INTERMITTENT_TOGGLE_INDEX]), 'YES')
        then Continue;

        JuncID := String(N.ID);
        CurveID := 'Control' + JuncID + 'Curve';
        if Length(CurveID) > 16 then
          CurveID := 'Control' + Copy(JuncID, 1, 6) + 'Curve';
        LegacyRules.Values['Control' + JuncID] := CurveID;
      end;
    if LegacyRules.Count > 0 then LegacyRules.Add('Patterns=');

    // Remove generated rule blocks
    I := 0;
    with Project.ControlRules do
      while I < Count do
      begin
        RuleID := GetRuleID(Strings[I]);
        J := RuleBlockEnd(Project.ControlRules, I);
        if (RuleID <> '') and
           ( IsIntermitRuleID(RuleID) or
             ( (LegacyRules.IndexOfName(RuleID) >= 0) and
               BlockRefersToGenerated(Project.ControlRules, I, J) ) ) then
        begin
          if LegacyRules.IndexOfName(RuleID) >= 0 then
            LegacyCurves.Add(LegacyRules.Values[RuleID]);
          for K := J - 1 downto I do Delete(K);
        end
        else Inc(I);
      end;

    // Remove the legacy float-valve curves those rules used
    for I := 0 to LegacyCurves.Count - 1 do
    begin
      if LegacyCurves[I] = '' then Continue;
      K := Project.Lists[CONTROLCURVE].IndexOf(LegacyCurves[I]);
      if K >= 0 then Project.DeleteItemOnly(CONTROLCURVE, K);
    end;
  finally
    LegacyRules.Free;
    LegacyCurves.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Returns True when junction N has any intermittent storage defined.
// ---------------------------------------------------------------------------
function JunctionHasIntermitStorage(N: TNode): Boolean;
var
  StorArea, StorHt: Single;
begin
  StorArea := 0;
  StorHt   := 0;
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_STOR_AREA_INDEX], StorArea);
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_STOR_HT_INDEX],  StorHt);
  Result := (StorArea > 0) or (StorHt > 0);
end;

// ---------------------------------------------------------------------------
// Returns True when junction N is currently a "live" intermittent demand
// node: the user has switched the toggle on AND has defined a storage tank.
// This is the single predicate that should gate generation of the
// synthetic storage/outfall/outlet network - keeping the toggle and the
// tank-size checks bundled together here prevents the two checks from
// drifting apart (which previously let a junction with leftover tank data
// but a toggle set back to NO still generate a (now unreferenced) network).
// ---------------------------------------------------------------------------
function JunctionIsIntermittent(N: TNode): Boolean;
begin
  Result := SameText(Trim(N.Data[JUNCTION_INTERMITTENT_TOGGLE_INDEX]), 'YES')
            and JunctionHasIntermitStorage(N);
end;

// ---------------------------------------------------------------------------
// Returns True if ID matches one of the synthetic object naming prefixes
// used for the intermittent-supply sub-network.
// ---------------------------------------------------------------------------
const
  GENERATED_PREFIXES: array[0..5] of String =
    ('_IS_ST_', '_Outfall_', '_L_Outfall_', 'W_OUTLET_', '_L_OUTLET_',
     '_C_OUTLET_');

function IsIntermitGeneratedID(const ID: String): Boolean;
var
  Prefix: String;
begin
  Result := False;
  for Prefix in GENERATED_PREFIXES do
    if Pos(Prefix, ID) = 1 then Exit(True);
end;

// ---------------------------------------------------------------------------
// True if ID starts with a generated-object prefix in any letter case.
// Used to stop the user naming their own node or link this way: IDs are
// matched without regard to case, so '_is_st_J1' would clash with the
// generated '_IS_ST_J1'.
// ---------------------------------------------------------------------------
function IsReservedObjectID(const ID: String): Boolean;
var
  Prefix: String;
begin
  Result := False;
  for Prefix in GENERATED_PREFIXES do
    if StartsText(Prefix, ID) then Exit(True);
end;

// ---------------------------------------------------------------------------
// Names in Project.Lists[ObjType] without the generated ones, one per line,
// for drop-down lists that must offer only the user's own objects.
// ---------------------------------------------------------------------------
function UserItemNames(const ObjType: Integer): String;
var
  I: Integer;
  ID: String;
  Kept: TStringList;
begin
  Kept := TStringList.Create;
  try
    for I := 0 to Project.Lists[ObjType].Count - 1 do
    begin
      ID := Project.Lists[ObjType].Strings[I];
      if not (IsIntermitGeneratedID(ID) or IsIntermitCurveID(ID)) then
        Kept.Add(ID);
    end;
    Result := Kept.Text;
  finally
    Kept.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Estimates a sensible world-coordinate spacing to lay out the synthetic
// sub-network near its parent junction. Only used as a fallback for a
// junction with no placed neighbours (see LocalSpacing).
//
// 1) If at least two junctions are placed far enough apart to measure a
//    real extent, use a fraction of that spread - this keeps the chain
//    sized sensibly relative to the rest of the network.
// 2) Otherwise (e.g. only one junction placed so far - a common case for a
//    small test project), fall back to a fraction of the project's average
//    conduit length, a proxy for "what a normal distance looks like here"
//    that - unlike the junctions' own coordinates - doesn't collapse to
//    zero with too few points to compare.
// 3) As a last resort (nothing else to learn a scale from), use a modest
//    fixed default. Deliberately NOT based on the raw magnitude of a
//    junction's X/Y, since projected coordinate systems (State Plane, UTM,
//    etc.) routinely use large false-easting/northing offsets unrelated to
//    the network's actual size, which would produce a wildly oversized gap.
// ---------------------------------------------------------------------------
function GetIntermitSpacing: Extended;
const
  MIN_SPACING = 10;
var
  I: Integer;
  N: TNode;
  L: TLink;
  XMin, XMax, YMin, YMax, Diag: Extended;
  HasAny: Boolean;
  LenSum: Extended;
  LenCount: Integer;
  Len: Single;
begin
  // 1) Spread of the project's junctions
  HasAny := False;
  XMin := 0; XMax := 0; YMin := 0; YMax := 0;
  with Project.Lists[JUNCTION] do
    for I := 0 to Count - 1 do
    begin
      N := TNode(Objects[I]);
      if (N.X = MISSING) or (N.Y = MISSING) then Continue;
      if not HasAny then
      begin
        XMin := N.X; XMax := N.X; YMin := N.Y; YMax := N.Y;
        HasAny := True;
      end
      else
      begin
        if N.X < XMin then XMin := N.X;
        if N.X > XMax then XMax := N.X;
        if N.Y < YMin then YMin := N.Y;
        if N.Y > YMax then YMax := N.Y;
      end;
    end;

  if HasAny then
  begin
    Diag := Sqrt(Sqr(XMax - XMin) + Sqr(YMax - YMin));
    if Diag > 0 then
    begin
      Result := Max(MIN_SPACING, Diag * 0.06);
      Exit;
    end;
  end;

  // 2) Average conduit length, if any conduits exist
  LenSum := 0;
  LenCount := 0;
  with Project.Lists[CONDUIT] do
    for I := 0 to Count - 1 do
    begin
      L := TLink(Objects[I]);
      Len := 0;
      if Uutils.GetSingle(L.Data[CONDUIT_LENGTH_INDEX], Len) and (Len > 0) then
      begin
        LenSum := LenSum + Len;
        Inc(LenCount);
      end;
    end;
  if LenCount > 0 then
  begin
    Result := Max(MIN_SPACING, (LenSum / LenCount) * 0.3);
    Exit;
  end;

  // 3) Fixed fallback
  Result := 50;
end;

// ---------------------------------------------------------------------------
// Layout of a junction's generated nodes: a compact "V" with its point at the
// junction. One arm holds the chain junction -> tank -> demand outfall, the
// other the leakage outfall. The shape is the same for every junction (so
// users learn to recognise it); only its size and direction change:
// - size: a fraction of the distance to the junction's nearest other node,
//   so clusters scale with how dense the network is around each junction;
// - direction: into the widest empty angle between the junction's links,
//   so the generated nodes stay off the pipes (unless that angle is
//   narrower than the V itself, e.g. at a junction with six or more links).
// ---------------------------------------------------------------------------
const
  LAYOUT_HALF_ANGLE        = 30 * Pi / 180; // half the opening of the V
  LAYOUT_NEIGHBOUR_FRACTION = 0.35;         // arm step / nearest-node distance
                                            // (demand outfall sits at 2 steps)

// Arm step for junction J: a fraction of the distance to its nearest
// non-generated node, or DefaultSpacing if it has no placed neighbours.
function LocalSpacing(J: TNode; const DefaultSpacing: Extended): Extended;
var
  T, I : Integer;
  N    : TNode;
  D, DMin: Extended;
begin
  DMin := -1;
  for T := JUNCTION to STORAGE do
    with Project.Lists[T] do
      for I := 0 to Count - 1 do
      begin
        N := TNode(Objects[I]);
        if (N = J) or (N.X = MISSING) or (N.Y = MISSING) then Continue;
        D := Sqrt(Sqr(N.X - J.X) + Sqr(N.Y - J.Y));
        if (D <= 0) or ((DMin >= 0) and (D >= DMin)) then Continue;
        if IsIntermitGeneratedID(Strings[I]) then Continue;
        DMin := D;
      end;
  if DMin > 0 then Result := LAYOUT_NEIGHBOUR_FRACTION * DMin
  else Result := DefaultSpacing;
end;

// Direction (radians) in which link L leaves junction J, taken towards its
// first bend point next to J or else its other end node. False if L does
// not connect to J or has no usable direction.
function LinkAngleAt(L: TLink; J: TNode; out A: Extended): Boolean;
var
  V    : PVertex;
  X, Y : Extended;
begin
  Result := False;
  A := 0;
  if L.Node1 = L.Node2 then Exit;
  if L.Node1 = J then
  begin
    if L.Node2 = nil then Exit;
    X := L.Node2.X;  Y := L.Node2.Y;
    if (L.Vlist <> nil) and (L.Vlist.Vfirst <> nil) then
    begin
      X := L.Vlist.Vfirst^.X;  Y := L.Vlist.Vfirst^.Y;
    end;
  end
  else if L.Node2 = J then
  begin
    if L.Node1 = nil then Exit;
    X := L.Node1.X;  Y := L.Node1.Y;
    if (L.Vlist <> nil) and (L.Vlist.Vfirst <> nil) then
    begin
      V := L.Vlist.Vfirst;              // vertices run Node1 -> Node2,
      while V^.Next <> nil do V := V^.Next;  // so the last is next to J
      X := V^.X;  Y := V^.Y;
    end;
  end
  else Exit;
  if (X = MISSING) or (Y = MISSING) then Exit;
  if (X = J.X) and (Y = J.Y) then Exit;
  A := ArcTan2(Y - J.Y, X - J.X);
  Result := True;
end;

// Direction (radians) of the middle of the widest empty angle between
// junction J's links (ignoring generated outlets). 0 (east) if it has none.
function OpenDirection(J: TNode): Extended;
var
  Angles : array of Extended;
  T, I, K, N: Integer;
  A, Gap, BestGap: Extended;
begin
  N := 0;
  for T := CONDUIT to OUTLET do
    with Project.Lists[T] do
      for I := 0 to Count - 1 do
        if LinkAngleAt(TLink(Objects[I]), J, A)
        and not IsIntermitGeneratedID(Strings[I]) then
        begin
          SetLength(Angles, N + 1);
          Angles[N] := A;
          Inc(N);
        end;

  if N = 0 then
  begin
    Result := 0;
    Exit;
  end;

  // Sort the angles (a junction has only a few links)
  for I := 1 to N - 1 do
  begin
    A := Angles[I];
    K := I - 1;
    while (K >= 0) and (Angles[K] > A) do
    begin
      Angles[K + 1] := Angles[K];
      Dec(K);
    end;
    Angles[K + 1] := A;
  end;

  // Widest gap, starting with the one that wraps round from last to first
  BestGap := Angles[0] + 2 * Pi - Angles[N - 1];
  Result  := Angles[N - 1] + BestGap / 2;
  for I := 1 to N - 1 do
  begin
    Gap := Angles[I] - Angles[I - 1];
    if Gap > BestGap then
    begin
      BestGap := Gap;
      Result  := Angles[I - 1] + Gap / 2;
    end;
  end;
end;

// Places a generated node at distance R and direction Angle (radians) from
// its junction, or leaves it unplaced (MISSING) if the junction itself has
// no map coordinates yet.
procedure PositionSyntheticNode(SynNode, JuncNode: TNode;
  const R, Angle: Extended);
begin
  if (JuncNode.X = MISSING) or (JuncNode.Y = MISSING) then
  begin
    SynNode.X := MISSING;
    SynNode.Y := MISSING;
  end
  else
  begin
    SynNode.X := JuncNode.X + R * Cos(Angle);
    SynNode.Y := JuncNode.Y + R * Sin(Angle);
  end;
end;

// ---------------------------------------------------------------------------
// Finds an existing node of type NType with the given ID, or creates one
// with default properties and adds it to the project.
// ---------------------------------------------------------------------------
function FindOrCreateNode(const NType: Integer; const ID: String): TNode;
var
  Idx: Integer;
begin
  Idx := Project.Lists[NType].IndexOf(ID);
  if Idx >= 0 then
  begin
    Result := TNode(Project.Lists[NType].Objects[Idx]);
    Exit;
  end;

  Result := TNode.Create;
  Result.Ntype := NType;
  Result.X := MISSING;
  Result.Y := MISSING;
  Result.OutFileIndex := -1;
  Result.RptFileIndex := -1;
  Result.ColorIndex := -1;
  Uutils.CopyStringArray(Project.DefProp[NType].Data, Result.Data);

  Project.Lists[NType].AddObject(ID, Result);
  Idx := Project.Lists[NType].Count - 1;
  Result.ID := PChar(Project.Lists[NType].Strings[Idx]);
end;

// ---------------------------------------------------------------------------
// Finds an existing link of type LType with the given ID, or creates one
// with default properties and adds it to the project. Updates the link's
// end nodes in either case, since a junction (or its synthetic nodes) may
// have been recreated between calls.
// ---------------------------------------------------------------------------
function FindOrCreateLink(const LType: Integer; const ID: String;
  Node1, Node2: TNode): TLink;
var
  Idx: Integer;
begin
  Idx := Project.Lists[LType].IndexOf(ID);
  if Idx >= 0 then
  begin
    Result := TLink(Project.Lists[LType].Objects[Idx]);
    Result.Node1 := Node1;
    Result.Node2 := Node2;
    Exit;
  end;

  Result := TLink.Create;
  Result.Ltype := LType;
  Result.Node1 := Node1;
  Result.Node2 := Node2;
  Result.OutFileIndex := -1;
  Result.RptFileIndex := -1;
  Result.ColorIndex := -1;
  Uutils.CopyStringArray(Project.DefProp[LType].Data, Result.Data);

  Project.Lists[LType].AddObject(ID, Result);
  Idx := Project.Lists[LType].Count - 1;
  Result.ID := PChar(Project.Lists[LType].Strings[Idx]);
end;

// ---------------------------------------------------------------------------
// Creates or updates the synthetic storage/outfall/outlet network for a
// single qualifying junction, and records the IDs it uses in the Wanted
// lists so SyncIntermitObjects can prune anything no longer needed.
// ---------------------------------------------------------------------------
procedure SyncOneJunction(N: TNode; const Spacing: Extended;
  WantedStorage, WantedOutfall, WantedOutlet: TStringList);
var
  JuncID, StorageID, OutfallID, LkOutfallID,
  WOutletID, LOutletID, COutletID,
  RatingCurveID, ControlCurveID       : String;
  StorNode, OutfallNode, LkOutfallNode: TNode;
  WOutlet, LOutlet, COutlet          : TLink;
  StorArea, DesiredRate, DesiredPressure,
  MinPressure, Coeff                 : Single;
  Step, Theta                        : Extended;
begin
  JuncID := String(N.ID);
  BuildIntermitIDs(JuncID, StorageID, OutfallID, LkOutfallID,
    WOutletID, LOutletID, COutletID);
  BuildIntermitCurveIDs(JuncID, RatingCurveID, ControlCurveID);

  WantedStorage.Add(StorageID);
  WantedOutfall.Add(OutfallID);
  WantedOutfall.Add(LkOutfallID);
  WantedOutlet.Add(WOutletID);
  WantedOutlet.Add(LOutletID);
  WantedOutlet.Add(COutletID);

  StorArea := 0;
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_STOR_AREA_INDEX], StorArea);

  // Size and direction of the "V" the generated nodes are laid out in
  Step := Spacing;
  Theta := 0;
  if (N.X <> MISSING) and (N.Y <> MISSING) then
  begin
    Step  := LocalSpacing(N, Spacing);
    Theta := OpenDirection(N);
  end;

  // --- Storage tank (functional shape, constant area = Atank) ---
  StorNode := FindOrCreateNode(STORAGE, StorageID);
  StorNode.Data[NODE_INVERT_INDEX]             := N.Data[NODE_INVERT_INDEX];
  StorNode.Data[STORAGE_MAX_DEPTH_INDEX]       := N.Data[JUNCTION_INTERMIT_STOR_HT_INDEX];
  StorNode.Data[STORAGE_INIT_DEPTH_INDEX]      := N.Data[JUNCTION_INTERMIT_STOR_INIT_DEPTH_INDEX];
  StorNode.Data[STORAGE_SURCHARGE_DEPTH_INDEX] := '0';
  StorNode.Data[STORAGE_GEOMETRY_INDEX]        := 'FUNCTIONAL';
  StorNode.Data[STORAGE_COEFF1_INDEX]          := '0';
  StorNode.Data[STORAGE_COEFF2_INDEX]          := '0';
  StorNode.Data[STORAGE_COEFF0_INDEX]          := Format('%.4f', [StorArea]);
  StorNode.Data[STORAGE_EVAP_FACTOR_INDEX]     := '0';
  PositionSyntheticNode(StorNode, N, Step, Theta + LAYOUT_HALF_ANGLE);

  // --- Demand outfall (end of the consumption outlet) ---
  OutfallNode := FindOrCreateNode(OUTFALL, OutfallID);
  OutfallNode.Data[NODE_INVERT_INDEX]       := N.Data[NODE_INVERT_INDEX];
  OutfallNode.Data[OUTFALL_TYPE_INDEX]      := 'FREE';
  OutfallNode.Data[OUTFALL_TIDE_GATE_INDEX] := 'NO';
  OutfallNode.Data[OUTFALL_ROUTETO_INDEX]   := '';
  PositionSyntheticNode(OutfallNode, N, 2 * Step, Theta + LAYOUT_HALF_ANGLE);

  // --- Leakage outfall (end of the leakage outlet) ---
  LkOutfallNode := FindOrCreateNode(OUTFALL, LkOutfallID);
  LkOutfallNode.Data[NODE_INVERT_INDEX]       := N.Data[NODE_INVERT_INDEX];
  LkOutfallNode.Data[OUTFALL_TYPE_INDEX]      := 'FREE';
  LkOutfallNode.Data[OUTFALL_TIDE_GATE_INDEX] := 'NO';
  LkOutfallNode.Data[OUTFALL_ROUTETO_INDEX]   := '';
  PositionSyntheticNode(LkOutfallNode, N, Step, Theta - LAYOUT_HALF_ANGLE);

  // --- Withdrawal outlet: Junction -> Storage tank ---
  DesiredRate := 0; DesiredPressure := 0; MinPressure := 0; Coeff := 0;
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_WITHDRAWAL_DESIRED_RATE_INDEX], DesiredRate);
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_WITHDRAWAL_DESIRED_PRESSURE_INDEX], DesiredPressure);
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_WITHDRAWAL_MIN_PRESSURE_INDEX], MinPressure);
  if DesiredPressure > MinPressure
  then Coeff := DesiredRate / Sqrt(DesiredPressure - MinPressure)
  else Coeff := 0;

  WOutlet := FindOrCreateLink(OUTLET, WOutletID, N, StorNode);
  WOutlet.Data[OUTLET_CREST_INDEX]    := '0';
  WOutlet.Data[OUTLET_TYPE_INDEX]     := 'FUNCTIONAL/DEPTH';
  WOutlet.Data[OUTLET_QCOEFF_INDEX]   := Format('%.6f', [Coeff]);
  WOutlet.Data[OUTLET_QEXPON_INDEX]   := N.Data[JUNCTION_INTERMIT_WITHDRAWAL_EXPONENT_INDEX];
  WOutlet.Data[OUTLET_FLAPGATE_INDEX] := 'YES';

  // --- Leakage outlet: Junction -> Leakage outfall ---
  LOutlet := FindOrCreateLink(OUTLET, LOutletID, N, LkOutfallNode);
  LOutlet.Data[OUTLET_CREST_INDEX]    := '0';
  LOutlet.Data[OUTLET_TYPE_INDEX]     := 'FUNCTIONAL/DEPTH';
  LOutlet.Data[OUTLET_QCOEFF_INDEX]   := N.Data[JUNCTION_LEAKAGE_COEFFICIENT_INDEX];
  LOutlet.Data[OUTLET_QEXPON_INDEX]   := N.Data[JUNCTION_LEAKAGE_EXPONENT_INDEX];
  LOutlet.Data[OUTLET_FLAPGATE_INDEX] := 'YES';

  // --- Consumption outlet: Storage tank -> Demand outfall ---
  COutlet := FindOrCreateLink(OUTLET, COutletID, StorNode, OutfallNode);
  COutlet.Data[OUTLET_CREST_INDEX]    := '0';
  COutlet.Data[OUTLET_TYPE_INDEX]     := 'TABULAR/DEPTH';
  COutlet.Data[OUTLET_QTABLE_INDEX]   := RatingCurveID;
  COutlet.Data[OUTLET_FLAPGATE_INDEX] := 'YES';
end;

// ---------------------------------------------------------------------------
// Finds the curve of type ObjType with the given ID, or creates an empty one.
// ---------------------------------------------------------------------------
function FindOrCreateCurve(const ObjType: Integer; const ID: String): TCurve;
var
  Idx: Integer;
begin
  Idx := Project.Lists[ObjType].IndexOf(ID);
  if Idx >= 0 then
  begin
    Result := TCurve(Project.Lists[ObjType].Objects[Idx]);
    Exit;
  end;
  Result := TCurve.Create;
  Project.Lists[ObjType].AddObject(ID, Result);
  Project.HasItems[ObjType] := True;
end;

// ---------------------------------------------------------------------------
// Creates or updates the two generated curves of a qualifying junction and
// records their IDs in WantedCurves:
//  - the consumption outlet's rating curve: (0, 0) and
//    (0.01, Base Consumption Rate);
//  - the float-valve control curve, which ramps the withdrawal outlet's
//    setting from ~1 down to 0 as the tank fills from the float valve
//    height to the tank height (only if the tank is taller than the valve).
// The curves are shown read-only in the Curve Editor (Uedit.EditCurve).
// ---------------------------------------------------------------------------
procedure SyncJunctionCurves(N: TNode; WantedCurves: TStringList);
const
  NSTEPS = 25;
var
  JuncID, RatingCurveID, ControlCurveID, Note: String;
  C            : TCurve;
  HTank, HFloat: Single;
  K            : Integer;
  X, Y, DX     : Extended;
begin
  JuncID := String(N.ID);
  BuildIntermitCurveIDs(JuncID, RatingCurveID, ControlCurveID);
  Note := 'Generated from junction ' + JuncID + ' (Intermittent Supply)';

  // --- Consumption outlet rating curve ---
  C := FindOrCreateCurve(RATINGCURVE, RatingCurveID);
  C.Comment   := Note;
  C.CurveType := 'Rating';
  C.CurveCode := 0;
  C.Xdata.Clear;
  C.Ydata.Clear;
  C.Xdata.Add('0');     C.Ydata.Add('0');
  C.Xdata.Add('0.01');  C.Ydata.Add(Trim(N.Data[JUNCTION_CONSUMPTION_BASE_RATE]));
  WantedCurves.Add(RatingCurveID);

  // --- Float-valve control curve ---
  HTank := 0;
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_STOR_HT_INDEX], HTank);
  HFloat := DEFAULT_FLOAT_VALVE_HT;
  Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_FLOAT_VALVE_HT_INDEX], HFloat);
  if HTank <= HFloat then Exit;   // no room to throttle - no curve or rule

  C := FindOrCreateCurve(CONTROLCURVE, ControlCurveID);
  C.Comment   := Note;
  C.CurveType := 'Control';
  C.CurveCode := 0;
  C.Xdata.Clear;
  C.Ydata.Clear;
  DX := (HTank - HFloat) / NSTEPS;
  for K := 0 to NSTEPS do
  begin
    X := HFloat + K * DX;
    if K = NSTEPS then X := HTank;   // avoid float drift on last point
    Y := Sqr(Tanh(5 * (HTank - X) / (HTank - HFloat)));
    C.Xdata.Add(Format('%.4g', [X]));
    C.Ydata.Add(Format('%.4g', [Y]));
  end;
  WantedCurves.Add(ControlCurveID);
end;

// ---------------------------------------------------------------------------
// Removes any generated curve of type ObjType whose ID is not in Wanted.
// ---------------------------------------------------------------------------
procedure PruneCurves(const ObjType: Integer; Wanted: TStringList);
var
  I: Integer;
begin
  for I := Project.Lists[ObjType].Count - 1 downto 0 do
    if IsIntermitCurveID(Project.Lists[ObjType].Strings[I]) and
       (Wanted.IndexOf(Project.Lists[ObjType].Strings[I]) < 0) then
      Project.DeleteItemOnly(ObjType, I);
end;

// ---------------------------------------------------------------------------
// Deletes the generated node or link at Index in the ObjType list, keeping
// the Browser's current item and the map highlight inside the list.
// ---------------------------------------------------------------------------
procedure DeleteSynthetic(const ObjType, Index: Integer);
var
  Obj  : TObject;
  Count: Integer;
begin
  Obj := Project.Lists[ObjType].Objects[Index];
  Project.Lists[ObjType].Delete(Index);
  if Project.IsLink(ObjType) then TLink(Obj).Free
  else TNode(Obj).Free;

  Count := Project.Lists[ObjType].Count;
  if Project.CurrentItem[ObjType] >= Count then
    Project.CurrentItem[ObjType] := Count - 1;
  if Count = 0 then Project.HasItems[ObjType] := False;
  if Assigned(MapForm) then MapForm.ClearHiliteIfDeleted(ObjType);
end;

// ---------------------------------------------------------------------------
// Removes any synthetic (auto-generated) object of type ObjType whose ID is
// not in the Wanted list - i.e., objects left over from a junction that was
// deleted, renamed, or had its intermittent settings turned off.
// ---------------------------------------------------------------------------
procedure PruneSynthetic(const ObjType: Integer; Wanted: TStringList);
var
  I: Integer;
begin
  with Project.Lists[ObjType] do
    for I := Count - 1 downto 0 do
      if IsIntermitGeneratedID(Strings[I]) and (Wanted.IndexOf(Strings[I]) < 0)
      then DeleteSynthetic(ObjType, I);
end;

// ---------------------------------------------------------------------------
// Builds the control rules generated from the intermittent junctions into
// Rules: one rule applying each junction's consumption pattern to its
// consumption outlet, then a float-valve rule for each junction whose tank
// is taller than its float valve. Uses the same qualifying test as the
// generated objects, so the rules only name objects that exist.
// ---------------------------------------------------------------------------
procedure BuildGeneratedRules(Rules: TStrings);
var
  I: Integer;
  N: TNode;
  JuncID, StorageID, OutfallID, LkOutfallID, WOutletID, LOutletID,
  COutletID, RatingCurveID, ControlCurveID, Pattern: String;
  HTank, HFloat: Single;
  Patterns, Valves: TStringList;
begin
  Rules.Clear;
  Patterns := TStringList.Create;
  Valves   := TStringList.Create;
  try
    with Project.Lists[JUNCTION] do
      for I := 0 to Count - 1 do
      begin
        N := TNode(Objects[I]);
        if not JunctionIsIntermittent(N) then Continue;

        JuncID := String(N.ID);
        BuildIntermitIDs(JuncID, StorageID, OutfallID, LkOutfallID,
          WOutletID, LOutletID, COutletID);
        BuildIntermitCurveIDs(JuncID, RatingCurveID, ControlCurveID);

        // Consumption pattern (one rule for all junctions)
        Pattern := Trim(N.Data[JUNCTION_CONSUMPTION_PATTERN]);
        if Pattern <> '' then
        begin
          if Patterns.Count = 0 then
          begin
            Patterns.Add('RULE ' + PATTERN_RULE_ID);
            Patterns.Add('IF SIMULATION TIME > 0');
            Patterns.Add('THEN OUTLET ' + COutletID +
              ' SETTING = TIMESERIES ' + Pattern);
          end
          else Patterns.Add('AND OUTLET ' + COutletID +
              ' SETTING = TIMESERIES ' + Pattern);
        end;

        // Float valve (same test as the control curve in SyncJunctionCurves)
        HTank := 0;
        Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_STOR_HT_INDEX], HTank);
        HFloat := DEFAULT_FLOAT_VALVE_HT;
        Uutils.GetSingle(N.Data[JUNCTION_INTERMIT_FLOAT_VALVE_HT_INDEX], HFloat);
        if HTank > HFloat then
        begin
          if Valves.Count > 0 then Valves.Add('');
          Valves.Add('RULE ' + BuildFloatValveRuleID(JuncID));
          Valves.Add('IF NODE ' + StorageID + ' DEPTH >= ' +
            Format('%.4g', [HFloat]));
          Valves.Add('THEN OUTLET ' + WOutletID + ' SETTING = CURVE ' +
            ControlCurveID);
        end;
      end;

    Rules.AddStrings(Patterns);
    if (Patterns.Count > 0) and (Valves.Count > 0) then Rules.Add('');
    Rules.AddStrings(Valves);
  finally
    Patterns.Free;
    Valves.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Rebuilds Project.GeneratedRules and the Controls list in the Browser.
// ---------------------------------------------------------------------------
procedure UpdateGeneratedRules;
begin
  BuildGeneratedRules(Project.GeneratedRules);
  Project.GetControlRuleNames;
  if Uglobals.CurrentList = CONTROL then
    Ubrowser.BrowserUpdate(CONTROL, Project.CurrentItem[CONTROL]);
end;

// ---------------------------------------------------------------------------
// Regenerates the in-memory storage/outfall/outlet network for every
// junction currently flagged as an intermittent demand node, and removes
// any previously-generated objects that no longer apply. Safe to call
// repeatedly (idempotent) - it is invoked before every project export
// (Save and Run) and after a project is opened.
// ---------------------------------------------------------------------------
procedure SyncIntermitObjects;
var
  WantedStorage, WantedOutfall, WantedOutlet, WantedCurves: TStringList;
  Spacing: Extended;
  I: Integer;
  N: TNode;
begin
  if Project = nil then Exit;
  if Project.Lists[JUNCTION] = nil then Exit;

  Spacing := GetIntermitSpacing;

  WantedStorage := TStringList.Create;
  WantedOutfall := TStringList.Create;
  WantedOutlet  := TStringList.Create;
  WantedCurves  := TStringList.Create;
  // Sorted so the prune steps below look names up by binary search
  WantedStorage.Sorted := True;
  WantedOutfall.Sorted := True;
  WantedOutlet.Sorted  := True;
  WantedCurves.Sorted  := True;
  try
    with Project.Lists[JUNCTION] do
      for I := 0 to Count - 1 do
      begin
        N := TNode(Objects[I]);
        if JunctionIsIntermittent(N) then
        begin
          SyncOneJunction(N, Spacing, WantedStorage, WantedOutfall, WantedOutlet);
          SyncJunctionCurves(N, WantedCurves);
        end;
      end;

    // Prune outlet links before their end nodes
    PruneSynthetic(OUTLET,  WantedOutlet);
    PruneSynthetic(STORAGE, WantedStorage);
    PruneSynthetic(OUTFALL, WantedOutfall);
    PruneCurves(RATINGCURVE,  WantedCurves);
    PruneCurves(CONTROLCURVE, WantedCurves);
    UpdateGeneratedRules;

    // The Browser's item list only re-reads its count in BrowserUpdate, so
    // refresh it if it is showing curves that may have just been added or
    // removed (otherwise a stale row could point past the end of the list).
    if Project.IsCurve(Uglobals.CurrentList) then
      Ubrowser.BrowserUpdate(Uglobals.CurrentList,
        Project.CurrentItem[Uglobals.CurrentList]);
  finally
    WantedStorage.Free;
    WantedOutfall.Free;
    WantedOutlet.Free;
    WantedCurves.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Deletes the generated item with the given ID from the ObjType list unless
// it is in Wanted. Returns True if something was deleted.
// ---------------------------------------------------------------------------
function DropIfUnwanted(const ObjType: Integer; const ID: String;
  Wanted: TStringList): Boolean;
var
  Idx: Integer;
begin
  Result := False;
  if Wanted.IndexOf(ID) >= 0 then Exit;
  Idx := Project.Lists[ObjType].IndexOf(ID);
  if Idx < 0 then Exit;
  if Project.IsCurve(ObjType) then Project.DeleteItemOnly(ObjType, Idx)
  else DeleteSynthetic(ObjType, Idx);
  Result := True;
end;

// ---------------------------------------------------------------------------
// Rebuilds (or removes) the generated objects and curves of one junction
// only - a cheap alternative to SyncIntermitObjects after editing a single
// junction. Neighbouring junctions' layouts are refreshed by the next full
// sync. Returns True if the junction has, or just lost, generated objects.
// ---------------------------------------------------------------------------
function SyncIntermitJunction(N: TNode): Boolean;
var
  Wanted: TStringList;
  JuncID, StorageID, OutfallID, LkOutfallID,
  WOutletID, LOutletID, COutletID,
  RatingCurveID, ControlCurveID: String;
begin
  Result := False;
  if (Project = nil) or (N = nil) then Exit;

  // One list is enough here: the IDs of different kinds never clash
  Wanted := TStringList.Create;
  try
    if JunctionIsIntermittent(N) then
    begin
      SyncOneJunction(N, GetIntermitSpacing, Wanted, Wanted, Wanted);
      SyncJunctionCurves(N, Wanted);
      Result := True;
    end;

    JuncID := String(N.ID);
    BuildIntermitIDs(JuncID, StorageID, OutfallID, LkOutfallID,
      WOutletID, LOutletID, COutletID);
    BuildIntermitCurveIDs(JuncID, RatingCurveID, ControlCurveID);

    // Links before their end nodes
    if DropIfUnwanted(OUTLET,  WOutletID,      Wanted) then Result := True;
    if DropIfUnwanted(OUTLET,  LOutletID,      Wanted) then Result := True;
    if DropIfUnwanted(OUTLET,  COutletID,      Wanted) then Result := True;
    if DropIfUnwanted(STORAGE, StorageID,      Wanted) then Result := True;
    if DropIfUnwanted(OUTFALL, OutfallID,      Wanted) then Result := True;
    if DropIfUnwanted(OUTFALL, LkOutfallID,    Wanted) then Result := True;
    if DropIfUnwanted(RATINGCURVE,  RatingCurveID,  Wanted) then Result := True;
    if DropIfUnwanted(CONTROLCURVE, ControlCurveID, Wanted) then Result := True;

    // The pattern rule covers all junctions, so rebuild the rules as a whole
    // (cheap: no lookups, one pass over the junctions)
    UpdateGeneratedRules;
  finally
    Wanted.Free;
  end;
end;

// ---------------------------------------------------------------------------
// Called after a junction's properties or position change: updates its
// generated objects at once and redraws the map if they are shown.
// ---------------------------------------------------------------------------
procedure RefreshIntermitAfterJunctionEdit(N: TNode);
begin
  if SyncIntermitJunction(N) and Uglobals.ShowIntermitStorNodes
  and Assigned(MapForm) then MapForm.RedrawMap;
end;

// ---------------------------------------------------------------------------
// Called after a junction is renamed or deleted (one-off actions): runs the
// full sync, which also removes objects left under the old name, and
// redraws the map if the generated objects are shown.
// ---------------------------------------------------------------------------
procedure RefreshIntermitAfterNetworkEdit;
begin
  SyncIntermitObjects;
  if Uglobals.ShowIntermitStorNodes and Assigned(MapForm) then
    MapForm.RedrawMap;
end;

end.
