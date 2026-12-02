unit Dcontrol;

{-------------------------------------------------------------------}
{                    Unit:    Dcontrol.pas                          }
{                    Project: EPA SWMM                              }
{                    Version: 5.2                                   }
{                    Date:    11/01/21     (5.2.0)                  }
{                    Author:  L. Rossman                            }
{                                                                   }
{   Form unit with a memo control that edits Rule-Based Controls.   }
{-------------------------------------------------------------------}

interface

uses
  SysUtils, Windows, Messages, Classes, Graphics, Controls,
  Forms, Dialogs, StdCtrls, Buttons, ExtCtrls, ComCtrls,
  System.UITypes,
  Uproject, Uglobals;

type
  TControlsForm = class(TForm)
    Memo1: TMemo;
    StatusBar1: TStatusBar;
    Panel1: TPanel;
    Panel2: TPanel;
    BtnOK: TButton;
    BtnCancel: TButton;
    BtnHelp: TButton;
    procedure BtnOKClick(Sender: TObject);
    procedure FormCreate(Sender: TObject);
    procedure BtnHelpClick(Sender: TObject);
    procedure FormKeyDown(Sender: TObject; var Key: Word;
      Shift: TShiftState);
    procedure FormShow(Sender: TObject);
  private
    { Private declarations }
  public
    { Public declarations }
    StartRule: String;
    Modified: Boolean;
    procedure ShowGeneratedRules;
  end;

//var
//  ControlsForm: TControlsForm;

implementation

{$R *.DFM}

procedure TControlsForm.FormCreate(Sender: TObject);
//-----------------------------------------------------------------------------
//  Form's OnCreate handler.
//-----------------------------------------------------------------------------
begin
  Memo1.Font.Style := Font.Style;
  Memo1.Lines.Assign(Project.ControlRules);
  Modified := false;
end;

procedure TControlsForm.FormShow(Sender: TObject);
//-----------------------------------------------------------------------------
//  Form's OnShow handler.
//-----------------------------------------------------------------------------
var
  I: Integer;
  S: String;
begin
  if Length(StartRule) > 0 then
  begin
    // Match the whole 'RULE <name>' line, so R1 is not found inside R10;
    // fall back to the first occurrence of the name
    S := Memo1.Text + sLineBreak;
    I := Pos('RULE ' + StartRule + sLineBreak, S);
    if I > 0 then Inc(I, Length('RULE '))
    else I := Pos(StartRule, S);
    if I > 0 then begin
      Memo1.SelStart := I - 1;
      Memo1.SelLength := Length(StartRule);
      Memo1.SetFocus;
      Memo1.Perform(EM_SCROLLCARET, 0, 0);   // bring the rule into view
    end;
  end;
end;

procedure TControlsForm.BtnOKClick(Sender: TObject);
//-----------------------------------------------------------------------------
//  OnClick handler for the OK button.
//-----------------------------------------------------------------------------
var
  I: Integer;
begin
  if Memo1.Modified then
  begin
    Modified := True;
    Project.ControlRules.Assign(Memo1.Lines);

    // Remove blank lines from end of control rules list
    with Project.ControlRules do
    begin
      for I := Count-1 downto 0 do
        if Length(Strings[I]) > 0 then break else Delete(I);
    end;

  end;
end;

procedure TControlsForm.ShowGeneratedRules;
//-----------------------------------------------------------------------------
//  Shows the rules generated from intermittent-supply junctions instead of
//  the user's rules, read-only (they are rebuilt from the junctions' data).
//-----------------------------------------------------------------------------
begin
  Memo1.Lines.Assign(Project.GeneratedRules);
  Memo1.ReadOnly := True;
  Memo1.WantReturns := False;   // let Enter/Esc reach the Close button
  Memo1.Color := clBtnFace;
  Memo1.Font.Color := clBtnText;
  Caption := 'Generated Control Rules (read-only)';
  StatusBar1.Panels[0].Text := ' Generated from Intermittent Supply ' +
    'junctions. Edit those junctions to change them.';
  BtnOK.Visible := False;
  BtnOK.Default := False;
  BtnCancel.Caption := 'Close';
  BtnCancel.Default := True;
end;

procedure TControlsForm.BtnHelpClick(Sender: TObject);
begin
  Application.HelpCommand(HELP_CONTEXT, 210740);
end;

procedure TControlsForm.FormKeyDown(Sender: TObject; var Key: Word;
  Shift: TShiftState);
begin
  if Key = VK_F1 then BtnHelpClick(Sender);
end;

end.
