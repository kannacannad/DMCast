unit TraceLog_u;

{ 传输跟踪日志：仅在定义 DMC_TRACE 时启用，用于排查传输速度异常。

  用法：
    TraceOpen('发送端');  // 在 exe 同目录建 <前缀>日志_YYYYMMDD_HHNNSS.log
    Trace('xxx');         // 每行带 HH:NN:SS.mmm 时间戳，写完立刻 Flush
    TraceClose;

  未定义 DMC_TRACE 时所有函数为空实现，不产生任何开销。 }

interface

uses
  Windows, SysUtils;

procedure TraceOpen(const Prefix: string);
procedure TraceClose;
procedure Trace(const s: string);
procedure TraceFmt(const fmt: string; const args: array of const);

implementation

{$IFDEF DMC_TRACE}

var
  FLogFile: TextFile;
  FLogOpen: Boolean = False;
  FLogLock: TRTLCriticalSection;

{ 数字补零到指定宽度 }
function PadN(v: Integer; width: Integer): string;
begin
  Result := IntToStr(v);
  while Length(Result) < width do
    Result := '0' + Result;
end;

procedure TraceOpen(const Prefix: string);
var
  exeDir, fileName: string;
  st: TSystemTime;
begin
  if FLogOpen then
    Exit;
  InitializeCriticalSection(FLogLock);

  exeDir := ExtractFilePath(ParamStr(0));
  GetLocalTime(st);
  fileName := exeDir + Prefix + '日志_'
    + IntToStr(st.wYear) + PadN(st.wMonth, 2) + PadN(st.wDay, 2)
    + '_' + PadN(st.wHour, 2) + PadN(st.wMinute, 2) + PadN(st.wSecond, 2)
    + '.log';

  AssignFile(FLogFile, fileName);
  try
    Rewrite(FLogFile);
    FLogOpen := True;
    Trace('日志开始: ' + fileName);
  except
    FLogOpen := False;
  end;
end;

procedure TraceClose;
begin
  if not FLogOpen then
    Exit;
  EnterCriticalSection(FLogLock);
  try
    Trace('日志结束');
    try
      CloseFile(FLogFile);
    except
    end;
    FLogOpen := False;
  finally
    LeaveCriticalSection(FLogLock);
  end;
end;

procedure Trace(const s: string);
var
  st: TSystemTime;
  line: string;
begin
  if not FLogOpen then
    Exit;
  EnterCriticalSection(FLogLock);
  try
    if not FLogOpen then
      Exit;
    GetLocalTime(st);
    line := Format('%.2d:%.2d:%.2d.%s ', [st.wHour, st.wMinute, st.wSecond,
      PadN(st.wMilliseconds, 3)]) + s;
    try
      Writeln(FLogFile, line);
      Flush(FLogFile);
    except
    end;
  finally
    LeaveCriticalSection(FLogLock);
  end;
end;

procedure TraceFmt(const fmt: string; const args: array of const);
begin
  Trace(Format(fmt, args));
end;

{$ELSE}

procedure TraceOpen(const Prefix: string);
begin
end;

procedure TraceClose;
begin
end;

procedure Trace(const s: string);
begin
end;

procedure TraceFmt(const fmt: string; const args: array of const);
begin
end;

{$ENDIF}

end.
