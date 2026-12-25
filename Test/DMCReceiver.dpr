program DMCReceiver;

{$APPTYPE CONSOLE}

uses
  FastMM4 in '..\Include\FastMM4.pas',
  FastMM4Messages in '..\Include\FastMM4Messages.pas',
  DMCReceiver_u in '..\Recv\DMCReceiver_u.pas',
  Negotiate_u in '..\Recv\Negotiate_u.pas',
  RecvData_u in '..\Recv\RecvData_u.pas',
  Config_u in '..\Public\Config_u.pas',
  Fifo_u in '..\Public\Fifo_u.pas',
  Func_u in '..\Public\Func_u.pas',
  Produconsum_u in '..\Public\Produconsum_u.pas',
  Protoc_u in '..\Public\Protoc_u.pas',
  SockLib_u in '..\Public\SockLib_u.pas',
  Console_u in '..\Public\Console_u.pas',
  TraceLog_u in '..\Public\TraceLog_u.pas',
  MyClasses in '..\Include\MyClasses.pas',
  FuncLib in '..\Include\FuncLib.pas',
  HouLog_u in '..\Include\HouLog_u.pas',
  Windows,
  SysUtils,
  fileReceiver_u in 'fileReceiver_u.pas';

{$R *.res}
var
  s, exeDir: string;

begin
  TraceOpen('接收端');
  Write(MY_CRLF_LINE);
  Writeln('DMCast(接收端) v2.1');

  { v2.1: 不再要求用户输入；默认保存到 exe 同目录的 接收文件\ 子目录。
    保存目录可由 SetRecvSaveDir 接口设置（发送端后续统一下发）。 }
  exeDir := ExtractFilePath(ParamStr(0));
  s := exeDir + '接收文件';

  SetRecvSaveDir(s);

  { v2.1 启动横幅 }
  System.Writeln('本机IP：' + GetLocalIP);
  System.Writeln('发送端IP：待连接');
  System.Writeln('等待连接发送端...');
  System.Writeln('保存目录：' + s);

  RunReceiver(s);
  TraceClose;
end.
