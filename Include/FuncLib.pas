{
  FuncLib.pas - reconstructed unit (original private lib not shipped on GitHub)

  Required by: Test/frmCastFile_u, Test/fileReader_u, Test/fileReceiver_u.
  Provides: GetSizeKMG / DiffTickCount / inet_ntoa (forwarded to
            Func_u / SockLib_u), plus MSecondToTimeStr / GetFileSize /
            OutDebug implemented here.
}
unit FuncLib;

interface
uses Windows, SysUtils, WinSock;

function GetSizeKMG(byteSize: Int64): string;
function DiffTickCount(tOld, tNew: DWORD): DWORD;
function inet_ntoa(inaddr: TInAddr): string;
function MSecondToTimeStr(ms: DWORD): string;
function GetFileSize(fileName: PAnsiChar): Int64;
{ v2.1 修复H1：超长路径(>MAX_PATH 260)存在性判断，\\?\ 前缀绕过长度限制 }
function PathExists(const APath: string): Boolean;
procedure OutDebug(const s: string);

implementation
uses Func_u, SockLib_u;

function GetSizeKMG(byteSize: Int64): string;
begin
  Result := Func_u.GetSizeKMG(byteSize);
end;

function DiffTickCount(tOld, tNew: DWORD): DWORD;
begin
  Result := Func_u.DiffTickCount(tOld, tNew);
end;

function inet_ntoa(inaddr: TInAddr): string;
begin
  Result := SockLib_u.inet_ntoa(inaddr);
end;

function MSecondToTimeStr(ms: DWORD): string;
var
  h, m, s: DWORD;
begin
  s := ms div 1000;
  m := s div 60;
  h := m div 60;
  s := s mod 60;
  m := m mod 60;
  Result := Format('%.2d:%.2d:%.2d', [h, m, s]);
end;

function GetFileSize(fileName: PAnsiChar): Int64;
var
  fh: THandle;
  hi: DWORD;
  lo: DWORD;
begin
  Result := -1;
  fh := FileOpen(string(fileName), fmOpenRead or fmShareDenyNone);
  if fh = THandle(-1) then
    Exit;
  try
    lo := Windows.GetFileSize(fh, @hi);
    if lo = DWORD(-1) then
      Result := -1
    else
      Result := Int64(hi) shl 32 or lo;
  finally
    FileClose(fh);
  end;
end;

{ v2.1 修复H1：先常规判断；失败且为绝对路径时，用 \\?\ 前缀再试 }
function PathExists(const APath: string): Boolean;
var
  p: string;
  attr: DWORD;
begin
  Result := False;
  if APath = '' then
    Exit;
  attr := Windows.GetFileAttributes(PChar(APath));
  if attr <> DWORD(-1) then
  begin
    Result := True;
    Exit;
  end;
  { 绝对路径（X:\... 或 UNC \\...）加 \\?\ 前缀支持超长路径 }
  if (Length(APath) >= 3) and (APath[2] = ':') then
    p := '\\?\' + APath
  else if Copy(APath, 1, 2) = '\\' then
    p := '\\?\UNC\' + Copy(APath, 3, MaxInt)
  else
    Exit;
  attr := Windows.GetFileAttributes(PChar(p));
  Result := attr <> DWORD(-1);
end;

procedure OutDebug(const s: string);
begin
  OutputDebugString(PChar('DMC: ' + s));
end;

end.
