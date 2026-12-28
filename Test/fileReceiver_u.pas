unit fileReceiver_u;

interface

uses
  Windows, Messages, SysUtils, MyClasses, WinSock,
  FuncLib, Config_u, Protoc_u, SockLib_u, HouLog_u, fileWriter_u,
  Fifo_u, TraceLog_u;

const
  MY_CRLF_LINE      = '┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈'#13#10;

var
  g_Nego            : Pointer;
  g_Fifo            : Pointer;
  g_TransState      : TTransState;
  g_GotComplete     : Boolean = False;    { 收到过 tsComplete，用于退出时弹窗判定 }

  { 保存目录（双击默认 exe 同目录；也可由发送端通过 SetRecvSaveDir 设置） }
  g_SaveDir         : string;
  g_SenderIP        : string;

  { 速度统计 }
  g_StatsTimer      : THandle;
  g_TransStartTime  : DWORD;
  g_TransPeriodStart: DWORD;
  g_LastPosBytes    : Int64;

  g_WaitTimer       : THandle;

procedure Writeln(s: string);
function RunReceiver(const FileName: string): Boolean;

{ 供发送端（或后续控制通道）下发接收文件保存目录。
  在 RunReceiver 之前调用可覆盖默认目录；在传输中调用不影响当前会话。 }
procedure SetRecvSaveDir(const Dir: string);

{ 取默认网卡的本机 IP 字符串 }
function GetLocalIP: string;

procedure OnTransStateChange(TransState: TTransState);
procedure DoDisplayStats;
implementation
{$INCLUDE DMCReceiver.inc}

{ TReceiverStats }

procedure OnTransStateChange(TransState: TTransState);
begin
  g_TransState := TransState;
  case TransState of
    tsNego:
      begin
        { "等待连接发送端" 已在启动横幅显示，此处不重复 }
      end;
    tsTransing:
      begin
        g_TransStartTime := GetTickCount;
        g_TransPeriodStart := g_TransStartTime;
        { 从协商会话取发送端 IP }
        if g_Nego <> nil then
          g_SenderIP := inet_ntoa(
            TInAddr(TReceiverThread(g_Nego).Nego.USocket.CtrlAddr.sin_addr.S_addr));
{$IFDEF CONSOLE}
        Writeln('已连接发送端 ' + g_SenderIP + '，开始接收...');
{$ENDIF}
      end;
    tsComplete:
      begin
        g_GotComplete := True;          { 状态随后会被 tsStop 覆盖，用独立标志记住 }
        DoDisplayStats;
        { 传输"完成"但一个字节都没收到时，明确红字报错，
          不再让接收端静默显示 bytes=0 没有任何提示 }
        if DMCStatsTotalBytes(g_Nego) <= 0 then
          WritelnWarnRed('警告：传输结束但未收到任何数据，请检查网络/发送端绑定地址/防火墙。')
        else
{$IFDEF CONSOLE}
          Writeln('Transfer Complete.');
{$ENDIF}
        SetEvent(g_WaitTimer);
      end;
    tsExcept:
      begin
{$IFDEF CONSOLE}
        Writeln('Transfer Except!');
{$ENDIF}
        SetEvent(g_WaitTimer);
      end;

    tsStop:
      begin
{$IFDEF CONSOLE}
        Writeln('Stop.');
{$ENDIF}
        SetEvent(g_WaitTimer);
      end;
  end;
end;

procedure DoDisplayStats;
var
  hOut              : THandle;
  conBuf            : TConsoleScreenBufferInfo;

  totalBytes, bwBytes: Int64;
  tickNow, tdiff    : DWORD;

  bw                : Double;
begin
  tickNow := GetTickCount;
  totalBytes := DMCStatsTotalBytes(g_Nego);

  if g_TransState = tsTransing then
  begin
    tdiff := DiffTickCount(g_TransPeriodStart, tickNow);
    bwBytes := totalBytes - g_LastPosBytes;
  end
  else
  begin
    tdiff := DiffTickCount(g_TransStartTime, tickNow);
    bwBytes := totalBytes;
  end;
  if tdiff = 0 then
    tdiff := 1;
  //平均带宽统计
  bw := bwBytes * 1000 / tdiff;         // Byte/s

  //显示状态
{$IFDEF CONSOLE}
  hOut := GetStdHandle(STD_OUTPUT_HANDLE);
  GetConsoleScreenBufferInfo(hOut, conBuf);
  conBuf.dwCursorPosition.X := 0;
  SetConsoleCursorPosition(hOut, conBuf.dwCursorPosition);

  Write(Format('bytes=%d(%s)'#9'speed=%s/s'#9#9,
    [totalBytes, GetSizeKMG(totalBytes), GetSizeKMG(Trunc(bw))]));
  if g_TransState <> tsTransing then
    WriteLn('');
{$ENDIF}

  g_LastPosBytes := totalBytes;
  g_TransPeriodStart := GetTickCount;
{$IFDEF DMC_TRACE}
  if (g_Fifo <> nil) then
    TraceFmt('FIFO DataPC [%s] | FreeMemPC [%s]',
      [TFifo(g_Fifo).DataPC.DumpState(), TFifo(g_Fifo).FreeMemPC.DumpState()]);
{$ENDIF}
end;

function ConsoleCtrlHandler(dwSignal: DWORD): BOOL; stdcall;
begin
  case dwSignal of
    CTRL_C_EVENT,                       //用户按下[Ctrl][C]。
    CTRL_BREAK_EVENT,                   //用户按下[Ctrl][Break]。
    CTRL_CLOSE_EVENT,                   //用户试图关闭控制台窗口。
    CTRL_LOGOFF_EVENT,                  //用户试图从系统注销。
    CTRL_SHUTDOWN_EVENT:                //用户试图关闭计算机。
      begin
        if g_Nego <> nil then
        begin
          DMCDataReaded(g_Fifo, 0);   // 唤醒阻塞在 DataPC/FreeMemPC 的 FileWriter 与 MakeSlice，保持原样
          SetEvent(g_WaitTimer);      // 交 RunReceiver 按安全顺序收尾：FileWriter.WaitFor → DMCNegoWaitEnded → DMCNegoDestroy → FileWriter.Free
        end;
      end;
  end;
end;

function GetLocalIP: string;
var
  netIf: TNetIf;
  i: Integer;
  nameStr: string;
begin
  Result := '未知';
  { 复用 SockLib.GetNetIf：eth0/eth1... 依次尝试，取第一个有效网卡 IPv4 }
  for i := 0 to 9 do
  begin
    nameStr := 'eth' + IntToStr(i);
    FillChar(netIf, SizeOf(netIf), 0);
    if TUDPSocket.GetNetIf(PAnsiChar(nameStr), netIf) then
    begin
      if netIf.addr.S_addr <> 0 then
      begin
        Result := inet_ntoa(TInAddr(netIf.addr.S_addr));
        Exit;
      end;
    end;
  end;
end;

procedure SetRecvSaveDir(const Dir: string);
begin
  if Dir <> '' then
    g_SaveDir := Dir;
end;

function RunReceiver(const FileName: string): Boolean;
var
  config            : TRecvConfig;
  FileWriter        : TFileWriter;
  saveDir           : string;
begin
  // v2.2: 保存目录以接口 SetRecvSaveDir 设置的值为准（命令行已写入）
  saveDir := FileName;
  if g_SaveDir <> '' then
    saveDir := g_SaveDir;

  //默认配置
  DMCConfigFill(config);

{$IFDEF EN_LOG}
  OutLog('File Save to ' + saveDir);
{$ENDIF}

  { 会话级循环——空闲态断线时完整重建会话（等价重启接收端进程），
    全新 socket 广播寻找发送端。传输态不受影响。 }
  repeat
    g_NeedRestart := False;
    g_GotComplete := False;               { 每轮会话重置完成标志 }
    ResetEvent(g_WaitTimer);

    g_Nego := DMCNegoCreate(@config, OnTransStateChange, g_Fifo);

    if g_Nego = nil then
    begin
{$IFDEF EN_LOG}
      OutLog('DMCNegoCreate Fail!');
{$ENDIF}
      Exit;
    end;

    SetConsoleCtrlHandler(@ConsoleCtrlHandler, True);
    FileWriter := TFileWriter.Create(saveDir, g_Fifo);

    while WaitForSingleObject(g_WaitTimer, 1000) = WAIT_TIMEOUT do
    begin
      if g_TransState = tsTransing then
        DoDisplayStats;
    end;

    FileWriter.WaitFor;                   //等待缓冲写入完成

    SetConsoleCtrlHandler(@ConsoleCtrlHandler, False);
    DMCNegoDestroy(g_Nego);             // 内部先 Terminate 关闭 socket，再 Free 等待线程退出
    g_Nego := nil;
    FileWriter.Free;
  until not g_NeedRestart;                { 断线则重建全新会话继续等待 }

  { 传输完成后弹窗提示（主线程，此时会话已结束、进程即将退出）。
    不能用 g_TransState=tsComplete：TReceiver.Execute 末尾会设 tsStop 覆盖它。 }
  if g_GotComplete then
    MessageBox(0, '文件接收完成。', '文件多播(接收端)',
      MB_ICONINFORMATION or MB_OK);
end;

procedure Writeln(s: string);
begin
  System.Write(s + #13#10 + MY_CRLF_LINE);
end;

{$IFDEF CONSOLE}

procedure MyOutLog2(level: TLogLevel; s: string);
begin
  System.Writeln(LOG_MSG_TYPE[level], ': ', s);
end;
{$ENDIF}

initialization
{$IFDEF EN_LOG}
{$IFDEF CONSOLE}
  OutLog2 := MyOutLog2;
{$ENDIF}
{$ENDIF}
  g_WaitTimer := CreateEvent(nil, True, False, nil);

finalization
  CloseHandle(g_WaitTimer);

end.

