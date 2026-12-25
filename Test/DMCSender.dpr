program DMCSender;

uses
  FastMM4 in '..\Include\FastMM4.pas',
  FastMM4Messages in '..\Include\FastMM4Messages.pas',
  {$IFDEF NO_DLL}
  DMCSender_u in '..\Send\DMCSender_u.pas',
  Negotiate_u in '..\Send\Negotiate_u.pas',
  Participants_u in '..\Send\Participants_u.pas',
  SendData_u in '..\Send\SendData_u.pas',
  Config_u in '..\Public\Config_u.pas',
  Fifo_u in '..\Public\Fifo_u.pas',
  Protoc_u in '..\Public\Protoc_u.pas',
  Produconsum_u in '..\Public\Produconsum_u.pas',
  Func_u in '..\Public\Func_u.pas',
  SockLib_u in '..\Public\SockLib_u.pas',
  Console_u in '..\Public\Console_u.pas',
  TraceLog_u in '..\Public\TraceLog_u.pas',
  Route_u in '..\Include\Route_u.pas',
  MyClasses in '..\Include\MyClasses.pas',
  FuncLib in '..\Include\FuncLib.pas',
  HouLog_u in '..\Include\HouLog_u.pas',
  {$ENDIF}
  Forms, Windows, SysUtils,
  frmCastFile_u in 'frmCastFile_u.pas' {frmCastFile};

{$R *.res}

{ 把英文技术异常翻译成用户看得懂的中文说明 }
function FriendlyError(const Msg: string): string;
begin
  if Pos('Property', Msg) > 0 then
    Result := '程序界面文件与程序版本不匹配，可能是文件被替换成了旧版本。'
      + #13#10 + '请重新解压完整的程序包后再运行。'
  else if (Pos('Bind Socket Error', Msg) > 0) or (Pos('10048', Msg) > 0) then
    Result := '网络端口被占用，通常是已经有一个发送端在运行。'
      + #13#10 + '请关闭其它发送端窗口后重新打开。'
  else if Pos('10049', Msg) > 0 then
    Result := '网卡或 IP 地址不可用。请在「传输的接口」处重新选择一块网卡。'
  else if (Pos('Access violation', Msg) > 0)
    or (Pos('Access denied', Msg) > 0) then
    Result := '没有权限访问目标位置。请尝试以管理员身份运行本程序，'
      + #13#10 + '或者换一个不需要管理员权限的保存位置。'
  else if Pos('GetNetIf Error', Msg) > 0 then
    Result := '没有找到可用的网卡。请确认网络已连接，'
      + #13#10 + '并在「传输的接口」处选择正确的网卡。'
  else if (Pos('File not found', Msg) > 0) or (Pos('找不到', Msg) > 0) then
    Result := '找不到指定的文件或文件夹。请确认路径存在且未被移动。'
  else if Pos('Out of memory', Msg) > 0 then
    Result := '内存不足。请关闭其它程序后重试，或者改为分批发送。'
  else
    Result := '程序遇到一个错误，已停止当前操作。' + #13#10#13#10
      + '错误信息，' + Msg + #13#10#13#10
      + '如果反复出现，请记录上面的信息以便排查。';
end;

begin
  TraceOpen('发送端');
  try
    Application.Initialize;
    Application.Title := 'DMCast';
    Application.CreateForm(TfrmCastFile, frmCastFile);
    Application.Run;
  except
    on E: Exception do
      MessageBox(0, PChar(FriendlyError(E.Message)), '文件多播',
        MB_ICONERROR or MB_OK);
  end;
  TraceClose;
end.

