unit DMCReceiver_u;

interface
uses
  Windows, Messages, SysUtils, MyClasses,
  FuncLib, Config_u, Protoc_u, Fifo_u,
  Negotiate_u, RecvData_u, HouLog_u;

type
  TReceiverThread = class(TThread)
  private
    FIo: TFifo;
    FNego: TNegotiate;
    FDp: TDataPool;
    FReceiver: TReceiver;
    FConfig: TRecvConfig;               { v2.2: 保存配置，断线重建会话用 }
    FOnTransStateChange: TOnTransStateChange;
  protected
    procedure Execute; override;
  public
    constructor Create(config: PRecvConfig; OnTransStateChange: TOnTransStateChange);
    destructor Destroy; override;
    procedure Terminate; overload;
  public
    property Io: TFifo read FIo;
    property Nego: TNegotiate read FNego;
  end;

  { v2.2: 断线后请求 RunReceiver 完整重建会话（等价重启进程） }
var
  g_NeedRestart: Boolean = False;

  //API接口

  //填充默认配置
procedure DMCConfigFill(var config: TRecvConfig); stdcall;

//开始会话  OnTransStateChange 可选
function DMCNegoCreate(config: PRecvConfig; OnTransStateChange: TOnTransStateChange;
  var lpFifo: Pointer): Pointer; stdcall;
//结束会话
function DMCNegoDestroy(lpNego: Pointer): Boolean; stdcall;

//等待数据缓冲区可读
function DMCDataReadWait(lpFifo: Pointer; var dwBytes: DWORD): Pointer; stdcall;
//数据已消耗(以从缓冲区取出),dwBytes=0 Disconnect
function DMCDataReaded(lpFifo: Pointer; dwBytes: DWORD): Boolean; stdcall;

//等待会话结束(确保安全断开会话)
function DMCNegoWaitEnded(lpNego: Pointer): Boolean; stdcall;

//统计已经传输Bytes
function DMCStatsTotalBytes(lpNego: Pointer): Int64; stdcall;

implementation

procedure DMCConfigFill(var config: TRecvConfig);
begin
  FillChar(config, SizeOf(config), 0);
  with config do
  begin
    with net do
    begin
      ifName := nil;                    //eth0 or 192.168.0.1 or 00-24-1D-99-64-D5 or nil
      localPort := 8090;                //9001
      remotePort := 9080;               //9000

{$IFDEF LOOPBACK_ADDR}
      mcastRdv := '127.0.0.1';          { 本机回环测试：单播代替广播 }
{$ELSE}
      mcastRdv := nil;
{$ENDIF}
      ttl := 1;

      //SOCKET OPTION
      sockSendBufSize := 0;             //default
      sockRecvBufSize := 8 * 1024 * 1024;   { 8MB：吸收突发流量、减少丢包；原 1MB }
    end;

    dmcMode := dmcFixedMode;
    blockSize := 1456;
  end;
end;

function DMCNegoCreate(config: PRecvConfig; OnTransStateChange: TOnTransStateChange;
  var lpFifo: Pointer): Pointer;
var
  Receiver          : TReceiverThread;
begin
  Receiver := TReceiverThread.Create(config, OnTransStateChange);
  lpFifo := Receiver.Io;
  Result := Receiver;
  Receiver.Resume;
end;

function DMCNegoDestroy(lpNego: Pointer): Boolean;
begin
  try
    Result := True;
    TReceiverThread(lpNego).Terminate;
    TReceiverThread(lpNego).Free;
  except on e: Exception do
    begin
      Result := False;
{$IFDEF EN_LOG}
      OutLog2(llError, e.Message);
{$ENDIF}
    end;
  end;
end;

function DMCDataReadWait(lpFifo: Pointer; var dwBytes: DWORD): Pointer;
var
  pos, bytes        : Integer;
begin
  if (lpFifo = nil) or (TFifo(lpFifo).DataPC = nil)
    or (TFifo(lpFifo).FreeMemPC = nil) then
  begin
    dwBytes := 0;
    Result := nil;
    Exit;
  end;
  pos := TFifo(lpFifo).DataPC.GetConsumerPosition;
  bytes := TFifo(lpFifo).DataPC.ConsumeContiguousMinAmount(dwBytes);
  if (bytes > (pos + bytes) mod DISK_BLOCK_SIZE) then
    Dec(bytes, (pos + bytes) mod DISK_BLOCK_SIZE);

  dwBytes := bytes;
  if bytes > 0 then
    Result := TFifo(lpFifo).GetDataBuffer(pos)
  else
    Result := nil;
end;

function DMCDataReaded(lpFifo: Pointer; dwBytes: DWORD): Boolean;
begin
  if (lpFifo = nil) or (TFifo(lpFifo).DataPC = nil)
    or (TFifo(lpFifo).FreeMemPC = nil) then
  begin
    Result := False;
    Exit;
  end;
  if (dwBytes > 0) then
  begin
    TFifo(lpFifo).DataPC.Consumed(dwBytes);
    TFifo(lpFifo).FreeMemPC.Produce(dwBytes);
  end
  else
  begin
    TFifo(lpFifo).DataPC.MarkEnd;
    TFifo(lpFifo).FreeMemPC.MarkEnd;
  end;
end;

function DMCNegoWaitEnded(lpNego: Pointer): Boolean;
begin
  try
    Result := True;
    TReceiverThread(lpNego).WaitFor;
  except on e: Exception do
    begin
      Result := False;
{$IFDEF EN_LOG}
      OutLog2(llError, e.Message);
{$ENDIF}
    end;
  end;
end;

function DMCStatsTotalBytes(lpNego: Pointer): Int64; stdcall;
begin
  try
    Result := TReceiverThread(lpNego).FNego.StatsTotalBytes;
  except on e: Exception do
    begin
      Result := -1;
{$IFDEF EN_LOG}
      OutLog2(llError, e.Message);
{$ENDIF}
    end;
  end;
end;

{ TReceiverThread }

constructor TReceiverThread.Create;
begin
  { v2.2: 保存配置和回调，供断线后重建全新会话使用 }
  FConfig := config^;
  FOnTransStateChange := OnTransStateChange;

  FIo := TFifo.Create(config^.blockSize);
  FNego := TNegotiate.Create(config, OnTransStateChange);

  FDp := TDataPool.Create;
  FReceiver := TReceiver.Create;
  inherited Create(True);
end;

destructor TReceiverThread.Destroy;
begin
  if Assigned(FIo) then
    FIo.Free;
  if Assigned(FDp) then
    FreeAndNil(FDp);
  if Assigned(FReceiver) then
    FreeAndNil(FReceiver);
  if Assigned(FNego) then
    FNego.Free;
  inherited;
end;

procedure TReceiverThread.Execute;
begin
  try
    { v2.2：会话级循环——传输完成后退出；空闲态断线则【重建全新会话】，
      等同于刚启动接收端：全新 socket 广播寻找发送端。
      注意：传输态(tsTransing)的断线不在本层处理，完全走原逻辑，
      不影响组播/多播传输效率与文件完整性。 }
    while not Terminated do
    begin
      if not FNego.StartNegotiate then
        Break;                          { 协商被中止（用户停止） }

      FDp.Init(FNego, FIo);
      FReceiver.Init(FNego, FDp);

      FReceiver.Execute;                { 空闲探活 + 数据接收 }

      if FReceiver.NeedReconnect then
      begin
        { 空闲态发送端消失：提示，通知 RunReceiver 层【完整重建会话】。
          不在本线程内重建 socket——那样句柄复用/事件残留会导致重连失败；
          交由上层像"重启进程"一样全新初始化，才与手动重启等效。 }
        System.Writeln('');
        System.Writeln('┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈');
        System.Writeln('发送端已断开连接，重新寻找发送端...');
        FIo.DataPC.MarkEnd;             { 唤醒阻塞的 FileWriter，让其正常退出 }
        g_NeedRestart := True;
        Break;                          { 线程结束，RunReceiver 负责重建 }
      end;

      { 传输完成/异常：正常收尾，结束会话 }
      if FNego.TransState <> tsComplete then
        FIo.DataPC.MarkEnd;
      Break;
    end;
  finally
    if FNego <> nil then
      FNego.TransState := tsStop;
  end;
end;

procedure TReceiverThread.Terminate;
begin
  inherited Terminate;

  try
    if FNego.TransState <> tsNego then
    begin
      FDp.Close;
      FNego.SendDisconnect();
      FNego.USocket.Close;
      FIo.Close;
    end
    else                                //会话期?
      FNego.StopNegotiate;
  except
  end;
end;

end.
 
