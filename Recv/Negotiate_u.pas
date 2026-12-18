{$INCLUDE def.inc}

unit Negotiate_u;

interface
uses
  Windows, Sysutils, WinSock, Func_u,
  Config_u, Protoc_u, SockLib_u, Console_u,
  Fifo_u, HouLog_u;

type
  TNegotiate = class(TObject)
  private
    FConfig: TRecvConfig;
    FUSocket: TUDPReceiverSocket;

    FTransState: TTransState;
    FOnTransStateChange: TOnTransStateChange;
    procedure SetTransState(const Value: TTransState);
  protected
    FDmcMode: Word;                     //工作模式
    FClientID: Integer;                 //会话ID
    FCapabilities: Word;                //功能特征

    { 统计 }
    FStatsTotalBytes: Int64;
  private
    //请求会话
    function SendConnectReq(): Integer;

    //让服务端开始传输
    function SendGo(): Integer;
  public
    constructor Create(config: PRecvConfig; OnTransStateChange: TOnTransStateChange);
    destructor Destroy; override;

    //会话控制
    function StartNegotiate(): Boolean;
    function StopNegotiate(): Boolean;

    //断开会话
    function SendDisconnect(): Integer;

    //会话状态
    property TransState: TTransState read FTransState write SetTransState;

    //统计
    property StatsTotalBytes: Int64 read FStatsTotalBytes write FStatsTotalBytes;

    property DmcMode: Word read FDmcMode write FDmcMode;
    property ClientID: Integer read FClientID;
    property Config: TRecvConfig read FConfig;
    property USocket: TUDPReceiverSocket read FUSocket;
  end;

implementation


{ Negotiate }

constructor TNegotiate.Create;
begin
  Move(config^, FConfig, SizeOf(FConfig));

  FOnTransStateChange := OnTransStateChange;
  FClientID := -1;

  case config^.dmcMode of
    dmcFixedMode: FDmcMode := DMC_FIXED;
    dmcStreamMode: FDmcMode := DMC_STREAM;
    dmcAsyncMode: FDmcMode := DMC_ASYNC;
    dmcFecMode: FDmcMode := DMC_FEC;
  end;

  { make the socket and print banner }
  FUSocket := TUDPReceiverSocket.Create(@FConfig.net);

{$IFDEF EN_LOG}
  OutLog(Format('UDP receiver at %s:%d on %s',
    [inet_ntoa(FUSocket.NetIf.addr), FConfig.net.localPort, FUSocket.NetIf.name]));
  OutLog(Format('Connect to %s:%d',
    [inet_ntoa(FUSocket.CtrlAddr.sin_addr), FConfig.net.remotePort]));
{$ENDIF}
end;

destructor TNegotiate.Destroy;
begin
  if Assigned(FUSocket) then
    FreeAndNil(FUSocket);
  inherited;
end;

function TNegotiate.SendConnectReq(): Integer;
var
  conReq            : TConnectReq;
begin
  conReq.opCode := htons(Word(CMD_CONNECT_REQ));
  conReq.reserved := 0;
  conReq.dmcMode := htons(FDmcMode);
  conReq.capabilities := htons(RECEIVER_CAPABILITIES);
  conReq.rcvbuf := htonl(FUSocket.RecvBufSize);
  Result := FUSocket.SendCtrlMsg(conReq, SizeOf(conReq));
end;

function TNegotiate.SendGo(): Integer;
var
  go                : TGo;
begin
  go.opCode := htons(Word(CMD_GO));
  go.reserved := 0;
  Result := FUSocket.SendCtrlMsg(go, SizeOf(go));
end;

function TNegotiate.SendDisconnect: Integer;
var
  disCon            : TDisconnect;
begin
  disCon.opCode := htons(Word(CMD_DISCONNECT));
  disCon.reserved := 0;
  Result := FUSocket.SendCtrlMsg(disCon, SizeOf(disCon));
end;

function TNegotiate.StartNegotiate(): Boolean;
var
  msgLen            : Integer;
  pMsg              : PServerControlMsg;
  msgBuf            : array[0..SizeOf(TServerControlMsg) + MAX_BLOCK_SIZE - 1] of Byte; //Fix SOCKET WSAEMSGSIZE  EERR (10040);
  connectReqSent    : Boolean;
  selResult         : Integer;   { L-04 fix }
  lastReqTick       : DWORD;     { 主动重发 CONNECT_REQ 计时 }
  reqInterval       : DWORD;     { 当前重发间隔（渐进退避，减少广播噪音） }
begin
  Result := False;
  Self.TransState := tsNego;
  connectReqSent := False;
  lastReqTick := GetTickCount;
  reqInterval := 2000;

  pMsg := @msgBuf;
  while not Result do
  begin
    { 主动重发 CONNECT_REQ：保证发送端重启后能被重新发现。
      间隔做渐进退避 2→4→8→16 秒（上限 16 秒），
      既不会因 HELLO 丢失而永久连不上，也避免空闲时持续高频广播。 }
    if DiffTickCount(lastReqTick, GetTickCount) >= reqInterval then
    begin
      connectReqSent := False;
      lastReqTick := GetTickCount;
      if reqInterval < 16000 then
        reqInterval := reqInterval * 2;
    end;

    if not LongBool(FDmcMode and (DMC_ASYNC or DMC_FEC))
      and not connectReqSent then
    begin
      if SendConnectReq() < 0 then
      begin
        Break;
      end;
      connectReqSent := True;
    end;

    { L-04 fix: 区分超时(0)与 socket 错误/已关闭(-1)，
      原先 <=0 一律 Continue 会在 Ctrl+C 关闭 socket 后死循环 }
    selResult := FUSocket.SelectSocks(@FUSocket.Socket, 1, 1.5, True);
    if selResult < 0 then
    begin
      Break;
    end;
    if selResult = 0 then
      Continue;

    msgLen := FUSocket.RecvCtrlMsg(msgBuf, SizeOf(msgBuf),
      PSockAddrIn(@FUSocket.CtrlAddr)^);

    if (msgLen < 0) then
    begin
{$IFDEF DMC_MSG_ERROR}
      OutLog(Format('problem getting data from client.errorno:%d', [GetLastError]));
{$ENDIF}
      Break;                            { don't panic if we get weird messages }
    end
    else if (msgLen = 0) then
      Continue;

    { R-04 fix: 按消息类型校验最小长度，避免短包读到未初始化栈数据 }
    if msgLen < SizeOf(Word) then
      Continue;
    case TOpCode(ntohs(pMsg^.opCode)) of
      CMD_CONNECT_REPLY:
        begin
          if msgLen < SizeOf(TConnectReply) then
            Continue;
          FClientID := ntohl(pMsg^.connectReply.clNr);
          FDmcMode := ntohs(pMsg^.hello.dmcMode);
          FCapabilities := ntohs(pMsg^.connectReply.capabilities);
          FConfig.blockSize := ntohl(pMsg^.connectReply.blockSize);
          { 读取发送端下发的保存盘符(C/D/E/F)，#0=不指定。
            reserved 由发送端按网络字节序(htons)写入，此处必须 ntohs 还原，
            否则在 x86 小端机子上取到的是高字节 0x00，盘符永远是 #0。 }
          { 发送端写入的是 SmallInt(Ord('C'))，未做字节序转换，
            因此这里必须按本机字节序直接取低字节，不能 ntohs。 }
          g_RecvDrive := UpCase(Char(Byte(pMsg^.connectReply.reserved)));
          if not (g_RecvDrive in ['C', 'D', 'E', 'F']) then
            g_RecvDrive := #0;
{$IFDEF EN_LOG}
          OutLog(Format('received message, cap=%-.8x', [FCapabilities]));
{$ENDIF}
          if LongBool(FCapabilities and CAP_NEW_GEN) then //支持组播
            FUSocket.SetDataAddrFromMsg(pMsg^.connectReply.mcastAddr);

          if FClientID >= 0 then
          begin
            { 连上发送端即时提示，不再停留在启动横幅的"待连接"。
              FCtrlAddr 已由 RecvCtrlMsg 回写为发送端实际 IP }
            System.Writeln('');
            System.Writeln('┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈┈');
            System.Writeln('已连接发送端 ' + inet_ntoa(FUSocket.CtrlAddr.sin_addr)
              + '，等待传输...');
            Result := True;
          end
          else
          begin
            { S-02 fix: 客户端已满，明确标记异常状态并通知上层，不再静默退出 }
{$IFDEF DMC_FATAL_ON}
            OutLog2(llFatal, 'Too many clients already connected');
{$ENDIF}
            Self.TransState := tsExcept;
          end;
          Break;
        end;
      CMD_SET_DRIVE:
        begin
          { 协商阶段也接收盘符广播，避免 REPLY 时点与用户最终选择不一致 }
          if msgLen < SizeOf(TOk) then
            Continue;
          g_RecvDrive := UpCase(Char(Byte(pMsg^.reserved)));
          if not (g_RecvDrive in ['C', 'D', 'E', 'F']) then
            g_RecvDrive := #0;
        end;
      CMD_HELLO_STREAMING,
        CMD_HELLO_NEW,
        CMD_HELLO:
        begin
          if msgLen < SizeOf(THello) then
            Continue;
          connectReqSent := False;
          reqInterval := 2000;          { 收到 HELLO，重置退避间隔 }

          FDmcMode := ntohs(pMsg^.hello.dmcMode);
          FCapabilities := ntohs(pMsg^.hello.capabilities);

          if LongBool(FCapabilities and CAP_NEW_GEN) then
          begin
            FConfig.blockSize := ntohs(pMsg^.hello.blockSize);
            FUSocket.SetDataAddrFromMsg(pMsg^.hello.mcastAddr);
          end;

          if LongBool(FDmcMode and (DMC_ASYNC or DMC_FEC)) then
          begin
            Result := True;
            Break;
          end
          else
            Continue;
        end;
      CMD_CONNECT_REQ,
        CMD_DATA,
        CMD_FEC: Continue;
{$IFDEF DMC_WARN_ON}
    else
      OutLog2(llWarn, Format('Unexpected command %-.4X',
        [ntohs(pMsg^.opCode)]));
{$ENDIF}
    end;
  end;                                  //end while

end;

function TNegotiate.StopNegotiate: Boolean;
begin
  FUSocket.Close;
end;

procedure TNegotiate.SetTransState(const Value: TTransState);
begin
  FTransState := Value;
  if Assigned(FOnTransStateChange) then
    FOnTransStateChange(Value);
end;

end.

