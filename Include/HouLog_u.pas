{
  HouLog_u.pas - reconstructed unit (original private lib not shipped on GitHub)

  Required by: SockLib_u, DMCReceiver_u, Recv/Negotiate_u, RecvData_u,
               DMCSender_u, Send/Negotiate_u, SendData_u, fileReader_u,
               fileReceiver_u (all 'uses HouLog_u').
  Provides: TLogLevel, LOG_MSG_TYPE, llDebug/llMsg/llWarn/llError/llFatal,
            OutLog, OutLog2 (procedure variable, hookable), _OutLog2.
  Default logging goes to OutputDebugString; no transmission behavior change.
}
unit HouLog_u;

interface
uses Windows, SysUtils;

type
  TLogLevel = (llDebug, llMsg, llWarn, llError, llFatal);

const
  LOG_MSG_TYPE: array[TLogLevel] of string = (
    'DEBUG', 'MSG', 'WARN', 'ERROR', 'FATAL');

procedure OutLog(const s: string);
procedure _OutLog2(level: TLogLevel; s: string);

var
  OutLog2: procedure(level: TLogLevel; s: string);

implementation

procedure OutLog(const s: string);
begin
  OutputDebugString(PChar('DMC: ' + s));
end;

procedure _OutLog2(level: TLogLevel; s: string);
begin
  OutputDebugString(PChar('DMC[' + LOG_MSG_TYPE[level] + ']: ' + s));
end;

initialization
  OutLog2 := _OutLog2;

end.
