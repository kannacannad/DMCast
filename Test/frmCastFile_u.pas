unit frmCastFile_u;

interface

uses
  Windows, Messages, SysUtils, Classes, Variants, Graphics, Controls, Forms,
  Dialogs, StdCtrls, XPMan, Buttons, ComCtrls, ExtCtrls, ImgList, WinSock,
  FuncLib, Config_u, Spin, ShellAPI, fileReader_u, ShlObj, Negotiate_u;

const
  WM_UPDATE_ONLINE  = WM_USER + 1;
  WM_AUTO_STOP      = WM_USER + 2;
  WM_FILE_POSITION  = WM_USER + 3;
  WM_TRANS_DONE     = WM_USER + 4;

type
  TfrmCastFile = class(TForm)
    dlgOpen1: TOpenDialog;
    XPManifest1: TXPManifest;
    stat1: TStatusBar;
    lvClient: TListView;
    Panel1: TPanel;
    edtFile: TStaticText;  { 显示"传到哪"或所选路径 }
    btnTrans: TButton;
    ImageList1: TImageList;
    pnl1: TPanel;
    btnStop: TButton;
    grp1: TGroupBox;
    lbl1: TLabel;
    lbl2: TLabel;
    lbl3: TLabel;
    lbl4: TLabel;
    lblSliceSize: TLabel;
    lblRexmit: TLabel;
    lblSpeed: TLabel;
    lblTransBytes: TLabel;
    grp2: TGroupBox;
    chkAutoSliceSize: TCheckBox;
    lbl5: TLabel;
    seSliceSize: TSpinEdit;
    { grp4/lbl6/lbl9/seWaitReceivers/seMaxWait(自动开始）、
      chkLoopStart(循环启动）、chkStreamMode(开启流模式）、lbl8(DMCast更多） }
    lblDriveHint1: TLabel;
    lblDriveHint2: TLabel;
    lblDriveHint3: TLabel;              { 缺盘回退说明 }
    cbbDrive: TComboBox;
    seRetriesUntilDrop: TSpinEdit;
    lbl7: TLabel;
    lblFile: TLabel;
    lblFileSize: TLabel;
    pb1: TProgressBar;
    tmrStats: TTimer;
    lbl10: TLabel;
    seXmitRate: TSpinEdit;
    cbbInterface: TComboBox;
    lbl11: TLabel;
    lbl12: TLabel;
    lblTotalTime: TLabel;
    cbb1: TComboBox;

    procedure StartSession;              { 原 btnStartClick，内部方法 }
    procedure btnStopClick(Sender: TObject);
    procedure btnTransClick(Sender: TObject);
    procedure FormCreate(Sender: TObject);
    procedure FormShow(Sender: TObject);
    procedure tmrStatsTimer(Sender: TObject);
    procedure FormClose(Sender: TObject; var Action: TCloseAction);
    procedure SpinEditChange(Sender: TObject);
    procedure cbb1Change(Sender: TObject);
    procedure cbbDriveDrawItem(Control: TWinControl; Index: Integer;
      Rect: TRect; State: TOwnerDrawState);
    procedure cbbDriveChange(Sender: TObject);   { 盘符实时下发 }
  private
    FNego: Pointer;
    FFifo: Pointer;
    FCurrentDrive: Char;                { 用户当前选择的盘符缓存，供工作线程读取 }
    FStopping: Boolean;                 { 停止流程重入保护 }

    FConfig: TSendConfig;
    procedure UpdateOnline(var Msg: TMessage); message WM_UPDATE_ONLINE;
    procedure OnAutoStop(var Msg: TMessage); message WM_AUTO_STOP;
    procedure OnTransDone(var Msg: TMessage); message WM_TRANS_DONE;

    procedure OnFilePosition(Sender: TFileReader);

    procedure LoadSaveConfig(isLoad: Boolean);
    procedure GetAllInterface;
    { 启动即监听 / 盘符实时下发 }
    procedure StartListening;
    function PickDriveChar: Char;
    function QueryDriveForReply: Char;   { 回 REPLY 前实时取盘符 }
  public

  end;

var
  frmCastFile       : TfrmCastFile;
  g_FileSize        : Int64;
  g_FileReader      : TFileReader;
  g_TransState      : TTransState;

  g_NrOnline        : Integer;
  { 传输是否已正常完成：完成后的成员移除属于正常收尾，不再标红叉 }
  g_TransDone       : Boolean = False;
  { 传输是否异常结束：由 tsExcept 置位，供 OnAutoStop 与正常完成后的 tsStop 区分 }
  g_TransExcept     : Boolean = False;
  { 速度统计 }
  g_TransStartTime  : DWORD;
  g_TransPeriodStart: DWORD;
  g_LastPosBytes    : Int64;

procedure OnTransStateChange(TransState: TTransState);
function OnPartsChange(index: Integer; addr: PSockAddrIn;
  lpParam: PClientParam): Boolean;

implementation
{$INCLUDE DMCSender.inc}




{$R *.dfm}

{ TSenderStats }

procedure OnTransStateChange(TransState: TTransState);
begin
  g_TransState := TransState;

  case TransState of
    tsNego:
      begin
        g_NrOnline := 0;
        frmCastFile.tmrStatsTimer(nil); //Stats Clear 0
{$IFDEF CONSOLE}
        Writeln('Start Negotiations...');
{$ENDIF}
      end;
    tsTransing:
      begin
        g_TransDone := False;           { 新一轮传输，重置完成标志 }
        g_TransExcept := False;         { 新一轮传输，清除上轮异常标志 }
        if g_FileReader <> nil then
          g_FileReader.Resume;

        g_TransStartTime := GetTickCount;
        g_TransPeriodStart := g_TransStartTime;
        frmCastFile.tmrStats.Enabled := True;
        //auto trans ?
        frmCastFile.btnTransClick(nil);
{$IFDEF CONSOLE}
        Writeln('Start Trans..');
{$ENDIF}
      end;
    tsComplete:
      begin
        g_TransDone := True;            { 之后成员离线按"已完成"处理 }
        frmCastFile.tmrStatsTimer(nil);
        frmCastFile.stat1.Panels[1].Text := '传输完成.';
        { 传输完成后接收端会陆续退出，FParts 里那些被标记离线的条目
          实际上是"已完成"，红叉容易被误读成传输失败。
          这里把在线表的图标统一改成无图标并标注已完成，与真掉线区分。
          本回调在工作线程，界面操作与弹窗都投递到主线程处理。 }
        PostMessage(frmCastFile.Handle, WM_TRANS_DONE, 0, 0);
{$IFDEF CONSOLE}
        Writeln('Transfer Complete.');
{$ENDIF}
      end;
    tsExcept:
      begin
        g_TransDone := False;           { 异常结束，离线仍按掉线显示红叉 }
        g_TransExcept := True;
        frmCastFile.tmrStats.Enabled := False;
{$IFDEF CONSOLE}
        Writeln('Transfer Except!');
{$ENDIF}
      end;

    tsStop:
      begin
        g_TransDone := False;           { 主动停止，离线仍按掉线显示红叉 }
        PostMessage(frmCastFile.Handle, WM_AUTO_STOP, 0, 0);
{$IFDEF CONSOLE}
        Writeln('Stop.');
{$ENDIF}
      end;
  end;
end;

function OnPartsChange(index: Integer; addr: PSockAddrIn;
  lpParam: PClientParam): Boolean;
var
  Item              : TListItem;
begin
  Result := True;

  if lpParam <> nil then
  begin                                 //Add
    Inc(g_NrOnline);

    Item := frmCastFile.lvClient.Items.Add;
    Item.Caption := IntToStr(index);
    Item.SubItems.Add(inet_ntoa(addr^.sin_addr));
  end
  else                                  //Remove
  begin

    Item := frmCastFile.lvClient.FindCaption(-1, IntToStr(index), False, False, False);
    if Assigned(Item) then
    begin
      { 已完成：用蓝色对勾(索引2)代替红叉，与在线(索引0 绿勾)和
        掉线(索引1 红叉)区分开。
        判据是 g_TransDone（发送端已把所有片发出并收到确认）。
        不能用"已发送字节数是否等于文件大小"来判断：那是发送端累计发出的量，
        多接收端时某一台掉线时该值同样接近总大小，会把它误标成已完成。 }
      if g_TransDone then
        Item.ImageIndex := 2
      else
        Item.ImageIndex := 1;
      Dec(g_NrOnline);
    end;
  end;

  PostMessage(frmCastFile.Handle, WM_UPDATE_ONLINE, 0, 0);
end;

procedure TfrmCastFile.tmrStatsTimer(Sender: TObject);
var
  totalBytes, bwBytes: Int64;
  tickNow, tdiff    : DWORD;
  rexmitBlocks      : dword;
  bw, percent       : double;
begin
  if g_TransState in [tsComplete, tsStop, tsExcept] then //停止?
    tmrStats.Enabled := False;

  if FNego = nil then
  begin
    tmrStats.Enabled := False;
    Exit;
  end;

  tickNow := GetTickCount;
  totalBytes := DMCStatsTotalBytes(FNego);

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

  //重传块统计
  rexmitBlocks := DMCStatsBlockRetrans(FNego);
  if (totalBytes = 0) or (rexmitBlocks < 1) then
    percent := 0
  else
    percent := rexmitBlocks * 100 / (totalBytes div FConfig.blockSize);

  //显示状态
  if g_FileSize > 0 then
    pb1.Position := totalBytes * 100 div g_FileSize;
  lblTransBytes.Caption := GetSizeKMG(totalBytes);
  lblSpeed.Caption := GetSizeKMG(Trunc(bw)) + '/s';
  lblRexmit.Caption := Format('%d(%.2f%%)', [rexmitBlocks, percent]);
  lblSliceSize.Caption := IntToStr(DMCStatsSliceSize(FNego));
  if g_TransState = tsTransing then
    lblTotalTime.Caption := MSecondToTimeStr(DiffTickCount(g_TransStartTime, tickNow));

  g_LastPosBytes := totalBytes;
  g_TransPeriodStart := GetTickCount;
end;

{ 从下拉文字中提取盘符字母(C/D/E/F)；下拉项形如"接收端C盘根目录(...)" }
function TfrmCastFile.QueryDriveForReply: Char;
begin
  { 该回调可能在工作线程中被调用，不能读 GUI 控件（线程不安全）。
    只返回 cbbDriveChange 时缓存好的字符即可。 }
  Result := FCurrentDrive;
end;

function TfrmCastFile.PickDriveChar: Char;
begin
  { 下拉项固定为：0=传到哪(不指定) 1=C 2=D 3=E 4=F
    直接按索引映射，不用解析文本——自绘 ComboBox 的 Text 可能为空，
    且描述文字里含多个 C(如"都有C盘吗")，按文本扫字符不可靠。 }
  Result := #0;
  case cbbDrive.ItemIndex of
    1: Result := 'C';
    2: Result := 'D';
    3: Result := 'E';
    4: Result := 'F';
  end;
end;

{ 启动即监听——只创建会话(bind 9080、广播HELLO)，不依赖文件、不建 reader }
procedure TfrmCastFile.StartListening;
var
  retry: Integer;
begin
  if FNego <> nil then
    Exit;
  lvClient.Clear;


  //默认配置
  DMCConfigFill(FConfig);

  if cbbInterface.ItemIndex > 0 then
    FConfig.net.ifName := PAnsiChar(cbbInterface.Text);
  FConfig.retriesUntilDrop := seRetriesUntilDrop.Value;
  FConfig.xmitRate := seXmitRate.Value;
  if chkAutoSliceSize.Checked then
    FConfig.flags := FConfig.flags + [dmcNotFullDuplex];
  FConfig.default_slice_size := seSliceSize.Value;
  FConfig.min_receivers := 0;
  FConfig.max_receivers_wait := 0;

  //创建会话：此时开始 bind 端口、发 HELLO、等待接收端连入。
  { bind 偶发 10048（上一会话 socket 尚未释放）时重试，避免弹错误框 }
  FNego := nil;
  retry := 0;
  while (FNego = nil) and (retry < 6) do
  begin
    try
      FNego := DMCNegoCreate(@FConfig, OnTransStateChange, OnPartsChange, FFifo);
    except
      on e: Exception do
      begin
        Inc(retry);
        if retry >= 6 then
        begin
          MessageBox(Handle, PChar('无法开始监听：' + e.Message + #13#10
            + '请关闭本程序后重新打开。'), '文件多播', MB_ICONERROR or MB_OK);
          Exit;
        end;
        Sleep(250);                    { 等旧 socket 释放后重试 }
      end;
    end;
  end;

  if Assigned(FNego) then
  begin
    { 关键：FNego 实际是 TSenderThread，真正的 TNegotiate 是它的私有字段。
      早先直接 TNegotiate(FNego).TargetDrive := ... 是强转到错误对象上，
      写入无效内存，导致盘符永远下发 0。必须走导出 API。 }
    FCurrentDrive := PickDriveChar;
    DMCSetTargetDrive(FNego, FCurrentDrive);
    DMCSetQueryDrive(FNego, QueryDriveForReply);
  end;
  btnStop.Enabled := Assigned(FNego) and Assigned(FFifo);
end;

{ 点传输时只做文件统计 + 创建 reader；会话在启动时已监听 }
procedure TfrmCastFile.StartSession;
var
  filePath          : string;
  dwDirs, dwFiles   : DWORD;
begin
  { 防重入：reader 已建说明本会话已就绪，不再重复统计/创建 }
  if g_FileReader <> nil then
    Exit;

  { 点传输：以此刻下拉的最终选择为准。这里只更新目标盘符，
    不在此发 UDP 广播——本方法也会在 tsTransing 回调(工作线程)中被调用，
    发广播会阻塞工作线程并拖慢 reader 启动，导致发送端把"FIFO 暂时空"
    误判为传输结束。广播由 btnTransClick 在主线程统一做。 }
  FCurrentDrive := PickDriveChar;
  if FNego <> nil then
    DMCSetTargetDrive(FNego, FCurrentDrive);

  filePath := edtFile.Caption;
  if not PathExists(filePath) then
  begin
    MessageBox(Handle, '文件不存在!', '提示', MB_ICONWARNING);
    Exit;
  end;

  pb1.Position := 0;
  pb1.Max := 100;
  stat1.Panels[1].Text := '大小统计中...';
  Application.ProcessMessages;

  dwDirs := 0;
  if (FileGetAttr(filePath) and faDirectory) = 0 then
  begin
    dwFiles := 1;
    g_FileSize := GetFileSize(PAnsiChar(filePath))
  end
  else
  begin
    dwFiles := 0;
    g_FileSize := GetDirectorySize(filePath, dwDirs, dwFiles);
  end;

  stat1.Panels[1].Text := Format('%d 个文件，%d 个文件夹 , 大小 %s (%d 字节)',
    [dwFiles, dwDirs, GetSizeKMG(g_FileSize), g_FileSize]);
  lblFileSize.Caption := GetSizeKMG(g_FileSize);
  pb1.Hint := Format('总数据 %d 字节', [g_FileSize]);

  if Assigned(FFifo) then
  begin
    g_FileReader := TFileReader.Create(filePath, FFifo);
    g_FileReader.OnFilePosition := OnFilePosition;
  end;
  btnStop.Enabled := Assigned(FNego) and Assigned(FFifo);
end;

procedure TfrmCastFile.OnAutoStop(var Msg: TMessage);
begin
  { 该消息由工作线程的 tsStop 回调投递。用户点停止时 btnStopClick 已在主线程
    完成全部清理并重新监听；此处若再走一遍 btnStopClick，会与新会话的 tsStop
    互相触发，形成无限循环（实测 5 秒内重复 100+ 次，表现为界面卡死）。
    故此处只更新界面状态，不再触发停止流程。 }
  g_TransExcept := False;               { 用户停止/重连前清理异常标志，避免残留误弹 }
  if FStopping then
    Exit;
  { 异常结束：TSenderThread.Execute 的 finally 会把 tsExcept 覆盖成 tsStop，
    因此这里靠 g_TransExcept 区分「异常结束」与「正常完成后的 tsStop」。
    弹窗后无确认地调用 btnStopClick(nil) 清理会话、终止 reader 并重建监听。 }
  if g_TransExcept then
  begin
    g_TransExcept := False;
    MessageBox(Handle, '传输异常结束：接收端掉线或长时间无响应，未完成的接收端请单独补发。',
      '文件多播', MB_ICONWARNING or MB_OK);
    btnStopClick(nil);
    Exit;
  end;
  btnStop.Enabled := Assigned(FNego);
end;

procedure TfrmCastFile.OnTransDone(var Msg: TMessage);
var
  s: string;
  i: Integer;
  item: TListItem;
begin
  { 传输结束时接收端陆续退出，列表里的红叉会被误认为传输失败。
    这里统一换成蓝色对勾(索引2)，表示已完成。 }
  for i := 0 to lvClient.Items.Count - 1 do
  begin
    item := lvClient.Items[i];
    if item.ImageIndex = 1 then
    begin
      item.ImageIndex := 2;
      if Pos('（已完成）', item.SubItems[0]) = 0 then
        item.SubItems[0] := item.SubItems[0] + '（已完成）';
    end;
  end;

  { 若有文件读取失败被跳过，一并列出，避免用户误以为全部传完 }
  if (g_FileReader <> nil) and (g_FileReader.SkippedFiles.Count > 0) then
  begin
    s := '文件传输完成，但有 ' + IntToStr(g_FileReader.SkippedFiles.Count)
      + ' 个文件未能读取，已跳过：'#13#10#13#10;
    for i := 0 to g_FileReader.SkippedFiles.Count - 1 do
    begin
      s := s + g_FileReader.SkippedFiles[i] + #13#10;
      if i >= 14 then                     { 最多列 15 个，避免弹窗过长 }
      begin
        s := s + '...（其余 ' + IntToStr(g_FileReader.SkippedFiles.Count - 15)
          + ' 个略）'#13#10;
        Break;
      end;
    end;
    MessageBox(Handle, PChar(s), '文件多播', MB_ICONWARNING or MB_OK);
  end
  else
    MessageBox(Handle, '文件传输完成。', '文件多播', MB_ICONINFORMATION or MB_OK);
end;

procedure TfrmCastFile.btnStopClick(Sender: TObject);
begin
  { 防重入：用户点停止 → DMCNegoDestroy → 线程退出触发 tsStop →
    PostMessage(WM_AUTO_STOP) → 再次进入本过程，会重复 StartListening，
    表现为停止按钮长时间闪烁 + bind 10048。 }
  if FStopping then
    Exit;
  FStopping := True;
  try

  { 停止前确认弹窗(Sender=nil 为内部调用，不重复弹） }
  if Assigned(Sender) then
    if MessageBox(Handle, '确认要停止吗？停止后无法断点续传'#13#10#13#10
      + '（如果已发送完成，确认结束即可）', '确认停止',
      MB_ICONQUESTION or MB_YESNO or MB_DEFBUTTON2) <> IDYES then
      Exit;

  btnStop.Enabled := False;
  frmCastFile.tmrStats.Enabled := False;

  if FNego <> nil then
  begin
    { 顺序很重要：必须先销毁会话(DMCNegoDestroy 内部会 FIo.Close，唤醒阻塞在
      DMCDataWriteWait 的 reader 线程)，再终止 reader。
      反过来先等 reader 会死锁：reader 等在 FIFO 空间，而消费方 TSender
      已被停止，FIFO 永远不会腾出空间。 }
    DMCNegoDestroy(FNego);
    FNego := nil;

    if g_FileReader <> nil then
    begin
      g_FileReader.Terminate;
      g_FileReader.Free;
      g_FileReader := nil;
    end;

    FFifo := nil;
    Sleep(200);                         { 给系统时间释放端口 }
  end;

  { 停止后立即启用下拉，不再依赖异步 g_TransState 回调 }
  cbbDrive.Enabled := True;
  btnTrans.Enabled := False;
  btnTrans.Caption := '传输';
  btnTrans.Tag := 0;

  StartListening;

  finally
    FStopping := False;
  end;
end;

procedure TfrmCastFile.btnTransClick(Sender: TObject);
begin
  if FNego = nil then
  begin
    { 会话应启动时已创建；若监听失败则此处补建后再操作 }
    StartListening;
    Exit;
  end;

  if not Assigned(Sender) then          //协商就绪后的内部调用
  begin
    btnTrans.Caption := '暂停';
    btnTrans.Tag := 1;
    Exit;
  end;

  with TButton(Sender) do
    case Tag of
      0:
        begin
          { 首次传输前确认弹窗(Sender=nil 内部调用不弹） }
          if MessageBox(Handle, '确认要开始传输了？一经开始不可中途停止！', '确认传输',
            MB_ICONQUESTION or MB_YESNO or MB_DEFBUTTON2) <> IDYES then
            Exit;
          { 点传输才建 reader（文件统计+打开源文件），随后真正开始发送 }
          StartSession;
          if g_FileReader = nil then
            Exit;
          { 主线程广播最终盘符，保证接收端用最后选择（此时发已不影响 reader） }
          FCurrentDrive := PickDriveChar;
          DMCSetTargetDrive(FNego, FCurrentDrive);
          DMCBroadcastDrive(FNego);
          DMCTransferCtrl(FNego, tcStart);
          Caption := '暂停';
          Tag := 1;
        end;
      1:
        begin
          DMCTransferCtrl(FNego, tcPause);
          Caption := '继续';
          Tag := 2;
        end;
      2:
        begin
          DMCTransferCtrl(FNego, tcStart);
          Caption := '暂停';
          Tag := 1;
        end;
    end;
end;

procedure TfrmCastFile.FormCreate(Sender: TObject);
var
  bmp: TBitmap;
begin
  pb1.DoubleBuffered := True;

  { 给接收端列表补一个"传输完成"图标（索引 2），蓝底白勾，
    与在线(索引0 绿球勾)、掉线(索引1 红叉)区分开。
    运行时绘制并追加，不改动 dfm 里的 ImageList 数据。 }
  bmp := TBitmap.Create;
  try
    bmp.Width := 16;
    bmp.Height := 16;
    { 先填成遮罩色，再把圆形区域画成蓝底，得到圆角外观 }
    bmp.Canvas.Brush.Color := clFuchsia;
    bmp.Canvas.FillRect(Rect(0, 0, 16, 16));

    bmp.Canvas.Brush.Color := $00C8702E;  { 蓝色底 }
    bmp.Canvas.Brush.Style := bsSolid;
    bmp.Canvas.Pen.Color := $00C8702E;
    bmp.Canvas.Ellipse(-1, -1, 17, 17);

    bmp.Canvas.Pen.Color := clWhite;
    bmp.Canvas.Pen.Width := 2;
    bmp.Canvas.MoveTo(3, 8);
    bmp.Canvas.LineTo(7, 12);
    bmp.Canvas.LineTo(13, 4);
    ImageList1.AddMasked(bmp, clFuchsia);
  finally
    bmp.Free;
  end;

  GetAllInterface;
  LoadSaveConfig(True);

  { 动态调整片块数默认不勾选。
    该选项会给配置附加 dmcNotFullDuplex，表示"网络无法边发边确认"，
    会关闭全双工流水线、退化为每片等一次往返，实测千兆网络下速度减半。
    仅在无线等丢包较多的环境下才需要开启。 }
  chkAutoSliceSize.Checked := False;
  { 保留 LoadSaveConfig 恢复的盘符选择，仅在无效时才置 0（不指定）。
    原先强制置0会导致用户选的盘符在启动监听时丢失。 }
  if (cbbDrive.ItemIndex < 0) or (cbbDrive.ItemIndex >= cbbDrive.Items.Count) then
    cbbDrive.ItemIndex := 0;
  FCurrentDrive := PickDriveChar;          { 初始化缓存，供 REPLY 实时读取 }
  { 取消"传到哪"的默认全选高亮，显示为普通提示文字 }
  { 传输按钮黄色(Delphi7 标准 TButton 不支持背景色，改字体黄色） }
  btnTrans.Font.Color := clYellow;

  { 启动即进入监听（bind 9080、广播 HELLO），无需点传输 }
  StartListening;
end;

procedure TfrmCastFile.FormShow(Sender: TObject);
begin
  { 焦点放在"发什么"下拉，避免 TEdit 全选高亮/输入法候选框 }
  Windows.SetFocus(cbb1.Handle);
  { 第二行路径区留空，选择后由 cbb1Change 填入 }
  { 原 btnStart 已删除，"传输"按钮需在此按文件有效性启用，否则永远灰色无法开始 }
  btnTrans.Enabled := PathExists(edtFile.Caption);
end;

procedure TfrmCastFile.UpdateOnline;
begin
  { 协商期间传输按钮保持可用（接收端上线后会陆续加入）。
    原逻辑 (tsNego and g_NrOnline>0) 会在"已有会话但暂无接收端"时误把按钮置灰，
    导致用户无法点击传输去启动协商、接收端也就永远连不上。 }
  if FNego <> nil then
    btnTrans.Enabled := True;
  stat1.Panels[0].Text := '接收端: '
    + IntToStr(g_NrOnline) + '/' + IntToStr(lvClient.Items.Count);
end;

procedure TfrmCastFile.GetAllInterface;
var
  phe               : PHostEnt;
  lpHost            : array[0..15] of Char;
  lpInAddr          : ^PInAddr;
begin
  with cbbInterface.Items do
  begin
    Clear;
    getHostName(lpHost, SizeOf(lpHost));
    phe := GetHostByName(lpHost);
    if Assigned(phe) then
    begin
      lpInAddr := Pointer(phe^.h_addr_list);
      repeat
        Add(inet_ntoa(lpInAddr^^));
        Inc(lpInAddr);
      until lpInAddr^ = nil;
    end;
    if Count > 0 then
      Insert(0, '::所有网络接口::');
  end;
end;

procedure TfrmCastFile.LoadSaveConfig(isLoad: Boolean);
var
  cfgFile           : string;
  szBuf             : array[0..MAX_PATH - 1] of char;
begin
  { L-03 fix: use ChangeFileExt instead of StrRScan mutating ParamStr(0) buffer }
  cfgFile := ChangeFileExt(ParamStr(0), '.ini');
  try
    if isLoad then
    begin
      GetPrivateProfileString('opt', 'file', '', szBuf, MAX_PATH, PChar(cfgFile));
      if szBuf <> '' then
      edtFile.Caption := szBuf;
      cbbInterface.ItemIndex := GetPrivateProfileInt('opt', 'ifIndex', 0, PChar(cfgFile));
      seSliceSize.Value := GetPrivateProfileInt('opt', 'sliceSize', 0, PChar(cfgFile));
      seXmitRate.Value := GetPrivateProfileInt('opt', 'xmitRate', 0, PChar(cfgFile));
      seRetriesUntilDrop.Value := GetPrivateProfileInt('opt', 'retriesUntilDrop', 30, PChar(cfgFile));
      { 恢复"发到哪里"盘符选择，否则启动监听时会丢成"不指定" }
      cbbDrive.ItemIndex := GetPrivateProfileInt('opt', 'driveIndex', 0, PChar(cfgFile));
    end
    else
    begin
      WritePrivateProfileString('opt', 'file', PChar(edtFile.Caption), PChar(cfgFile));
      WritePrivateProfileString('opt', 'ifIndex', PChar(IntToStr(cbbInterface.ItemIndex)), PChar(cfgFile));
      WritePrivateProfileString('opt', 'sliceSize', PChar(IntToStr(seSliceSize.Value)), PChar(cfgFile));
      WritePrivateProfileString('opt', 'xmitRate', PChar(IntToStr(seXmitRate.Value)), PChar(cfgFile));
      WritePrivateProfileString('opt', 'retriesUntilDrop', PChar(IntToStr(seRetriesUntilDrop.Value)), PChar(cfgFile));
      WritePrivateProfileString('opt', 'driveIndex', PChar(IntToStr(cbbDrive.ItemIndex)), PChar(cfgFile));
    end;
  except
    on E: Exception do
      OutDebug('处理配置文件异常!' + E.Message);
  end;
end;

procedure TfrmCastFile.FormClose(Sender: TObject;
  var Action: TCloseAction);
begin
  LoadSaveConfig(False);
end;

procedure TfrmCastFile.SpinEditChange(Sender: TObject);
begin
  if (TSpinEdit(Sender).Text <> '') and (TSpinEdit(Sender).Value < 0) then
    TSpinEdit(Sender).Value := 0;
end;

procedure TfrmCastFile.OnFilePosition(Sender: TFileReader);
begin
  stat1.Panels[1].Text := Sender.CurrentFile;
end;

procedure TfrmCastFile.cbbDriveChange(Sender: TObject);
begin
  { 缓存当前选择（工作线程回 REPLY 时读它），并同步给会话对象 }
  FCurrentDrive := PickDriveChar;
  if FNego <> nil then
  begin
    DMCSetTargetDrive(FNego, FCurrentDrive);
    { 无论接收端先后启动，改下拉后立即广播，接收端即时切换保存盘 }
    DMCBroadcastDrive(FNego);
  end;
end;

procedure TfrmCastFile.cbbDriveDrawItem(Control: TWinControl; Index: Integer;
  Rect: TRect; State: TOwnerDrawState);
var
  cb: TComboBox;
  txt, head, tail: string;
  p: Integer;
  oldColor: TColor;
begin
  cb := TComboBox(Control);
  txt := cb.Items[Index];
  p := Pos('(', txt);
  if p > 0 then
  begin
    head := Copy(txt, 1, p - 1);
    tail := Copy(txt, p, MaxInt);
  end
  else
  begin
    head := txt;
    tail := '';
  end;

  oldColor := cb.Canvas.Font.Color;
  cb.Canvas.FillRect(Rect);
  if odSelected in State then
    cb.Canvas.Brush.Color := clHighlight
  else
    cb.Canvas.Brush.Color := cb.Color;
  if odSelected in State then
    cb.Canvas.Font.Color := clHighlightText
  else
    if cb.Enabled then
      cb.Canvas.Font.Color := clWindowText
    else
      cb.Canvas.Font.Color := clBtnShadow;

  cb.Canvas.TextOut(Rect.Left + 2, Rect.Top + 1, head);
  if tail <> '' then
  begin
    cb.Canvas.Font.Color := clRed;
    cb.Canvas.TextOut(Rect.Left + 2 + cb.Canvas.TextWidth(head),
      Rect.Top + 1, tail);
  end;
  cb.Canvas.Font.Color := oldColor;
end;

procedure TfrmCastFile.cbb1Change(Sender: TObject);
var
  info              : TBrowseinfo;
  Dir               : array[0..266] of char;
  Itemid            : PitemIDList;
begin
  case cbb1.ItemIndex of
    1:
      begin
        if dlgOpen1.Execute then
        begin
          edtFile.Caption := dlgOpen1.FileName;
          btnTrans.Enabled := True;      { 选好文件后启用传输按钮 }
        end;
        Exit;
      end;

    2:
      begin
        with info do
        begin
          hwndOwner := self.Handle;
          pidlRoot := nil;
          pszDisplayName := nil;
          lpszTitle := '请选择需要传输的目录';
          ulFlags := 0;                 {“0”表示返回控制面板、回收站等目录，“1”则反之}
          lpfn := nil;
          lParam := 0;
          iImage := 0;
        end;

        ItemId := SHBrowseForFolder(info);
        if ItemId <> nil then
        begin
          SHGetPathFromIDList(ItemId, @Dir);
          edtFile.Caption := string(Dir);
          btnTrans.Enabled := True;      { 选好目录后启用传输按钮 }
        end;
      end;
  end;
end;

end.

