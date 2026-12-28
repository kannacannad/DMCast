unit fileWriter_u;

interface
uses
  Windows, SysUtils, Classes, Config_u, fileProtoc_u, TraceLog_u;

const
  { 文件读写块：纯本地 IO，不影响网络协议(blockSize 仍为 1456) }
  FILE_IO_CHUNK = 64 * 1024;

{ 红色警告文字（接收端控制台界面），供 fileReceiver_u 调用 }
procedure WritelnWarnRed(const s: string);

{ 写盘致命错误标志：由 WarnAndStay 置位，供 TReceiver.Execute 主动通知发送端 }
var
  g_RecvFatal: Boolean = False;

type
  TFileWriter = class(TThread)
  private
    FPath: string;
    FFifo: Pointer;
    FDbgCount: Integer;                 { 已处理文件计数，用于限制刷屏频率 }
    { v2.2 H2：致命错误时红字警告并保持窗口常驻，不 Halt 强关进程 }
    procedure WarnAndStay(const s: string);
  protected
    procedure Execute; override;
  public
    constructor Create(Path: string; lpFifo: Pointer);
    destructor Destroy; override;
  end;

implementation
{$INCLUDE DMCReceiver.inc}


{ 红色警告文字（接收端控制台界面） }
procedure WritelnWarnRed(const s: string);
var
  hOut: THandle;
  csbi: TConsoleScreenBufferInfo;
  oldAttr: Word;
begin
  hOut := GetStdHandle(STD_OUTPUT_HANDLE);
  if GetConsoleScreenBufferInfo(hOut, csbi) then
  begin
    oldAttr := csbi.wAttributes;
    SetConsoleTextAttribute(hOut, FOREGROUND_RED or FOREGROUND_INTENSITY);
    try
      System.Write(s + #13#10);
    finally
      SetConsoleTextAttribute(hOut, oldAttr);
    end;
  end
  else
    System.Write(s + #13#10);
end;

{ >260 字符长路径：对齐发送端 PathExists 的 \\?\ 前缀处理 }
function LongPath(const p: string): string;
var
  s: string;
begin
  s := StringReplace(p, '/', '\', [rfReplaceAll]);
  if (Length(s) > 2) and (s[2] = ':') and (Copy(s, 1, 4) <> '\\?\') then
    Result := '\\?\' + s
  else
    Result := s;
end;

{ TFileWriter }

procedure TFileWriter.WarnAndStay(const s: string);
begin
  g_RecvFatal := True;
{$IFDEF DMC_TRACE}
  TraceFmt('FATAL %s', [s]);
{$ENDIF}
  WritelnWarnRed(s);
  Writeln('接收已停止。请关闭本窗口退出。');
  { 不 Halt、不 Exit：保持本线程存活使红字警告常驻可见。
    主程序会卡在 FileWriter.WaitFor，控制台不关闭；用户点窗口关闭时进程终止。 }
  while not Terminated do
    Sleep(200);
end;

constructor TFileWriter.Create(Path: string; lpFifo: Pointer);
begin
  { R-03 fix: 空路径会导致 FPath[0] 越界 }
  if Length(Path) = 0 then
    raise Exception.Create('文件保存目录不能为空');
  FPath := Path;
  if not (FPath[Length(FPath)] in ['\', '/']) then
    FPath := FPath + '\';

  FFifo := lpFifo;
  inherited Create(False);
end;

destructor TFileWriter.Destroy;
begin
  inherited;
end;

procedure TFileWriter.Execute;
var
  lpBuf             : PByte;
  dwBytes           : DWORD;

  sFile, sDir       : string;
  fileName          : string;
  fileSize, lastSize: Int64;
  savedPos          : Int64;
  placeholder       : AnsiChar;         { 空目录占位文件内容 }
  FileStrm          : TFileStream;
  driveChecked      : Boolean;          { 盘符有效性只检查/提示一次 }
  checkedDrive      : Char;             { 上一次已校验过的盘符 }
  useFallback       : Boolean;          { 盘符不存在 → 回退默认目录 }
  headBuf           : array[0..32767] of Byte;
  headGot, headNeed, n: Integer;
  pHead             : PFileInfo;
begin
  driveChecked := False;
  useFallback := False;
  FDbgCount := 0;
  try
  while True do                         //确保缓冲区数据完全写入
  begin
    { 文件信息：先读满 12 字节头，再读满剩余文件名。
      文件头可能跨越 FIFO 环形末端，DMCDataReadWait 一次只能返回到末端为止的连续字节，
      因此必须分段读取并在每段后 DMCDataReaded 推进消费者，不能靠 goto 重读同一位置。 }
    headGot := 0;
    while headGot < SizeOf(TFInfoHead) do
    begin
      dwBytes := SizeOf(TFInfoHead) - headGot;
      lpBuf := DMCDataReadWait(FFifo, dwBytes);
      if (lpBuf = nil) then Exit;
      n := dwBytes;
      if n > SizeOf(TFInfoHead) - headGot then
        n := SizeOf(TFInfoHead) - headGot;
      Move(lpBuf^, headBuf[headGot], n);
      Inc(headGot, n);
      DMCDataReaded(FFifo, n);
    end;

    pHead := PFileInfo(@headBuf[0]);
    if (pHead^.head.size < SizeOf(TFInfoHead))
      or (pHead^.head.size > 32768) then
    begin
{$IFDEF DMC_TRACE}
      TraceFmt('FWARN headsize=%d', [pHead^.head.size]);
{$ENDIF}
      WarnAndStay('警告，文件头长度异常，接收已停止。');
      Exit;
    end;

    headNeed := pHead^.head.size;
    while headGot < headNeed do
    begin
      dwBytes := headNeed - headGot;
      lpBuf := DMCDataReadWait(FFifo, dwBytes);
      if (lpBuf = nil) then Exit;
      n := dwBytes;
      if n > headNeed - headGot then
        n := headNeed - headGot;
      Move(lpBuf^, headBuf[headGot], n);
      Inc(headGot, n);
      DMCDataReaded(FFifo, n);
    end;
    headBuf[headNeed - 1] := 0;         { 确保文件名零终止 }

    fileSize := pHead^.head.fileSize;
    fileName := PChar(@headBuf[SizeOf(TFInfoHead)]);
{$IFDEF DMC_TRACE}
    TraceFmt('FENTER fileSize=%d path=%s', [fileSize, fileName]);
{$ENDIF}

    { 盘符下发时保存到该盘根目录，否则用接收端默认目录。
      盘符不存在时不再停止接收，自动回退默认目录并提示一次。 }
    if g_RecvDrive in ['C', 'D', 'E', 'F'] then
      begin
        { 盘符可能中途被发送端改掉，换了盘就重新校验一次 }
        if driveChecked and (g_RecvDrive <> checkedDrive) then
        begin
          driveChecked := False;
          useFallback := False;
        end;
        if not driveChecked then
        begin
          driveChecked := True;
          checkedDrive := g_RecvDrive;
          useFallback := not DirectoryExists(g_RecvDrive + ':\');
          if useFallback then
            WritelnWarnRed('警告：本机不存在发送端指定的盘 ' + g_RecvDrive
              + ':，已自动改用默认目录：' + FPath);
        end;
        if useFallback then
          sFile := FPath + fileName
        else
          sFile := g_RecvDrive + ':\' + fileName;
      end
      else
        sFile := FPath + fileName;

    { 空目录标记 = fileSize=0 且文件名以 '\' 结尾（与原版结构兼容） }
    if (fileSize = 0) and (Length(fileName) > 0)
      and (fileName[Length(fileName)] = '\') then
    begin
      { sFile 已在上方按"指定盘/回退默认目录"算好，此处直接沿用，保持一致 }
      { 关键：ForceDirectories 对尾部反斜杠在 Delphi7 下会失败，必须去掉 }
      while (Length(sFile) > 3) and (sFile[Length(sFile)] in ['\', '/']) do
        SetLength(sFile, Length(sFile) - 1);
      if not DirectoryExists(LongPath(sFile)) then
        ForceDirectories(LongPath(sFile));
      { 用户方案：空目录内写 1 字节占位文件，使其不为空，避免"空目录无法下发" }
      try
        FileStrm := TFileStream.Create(LongPath(sFile) + '\_空目录占位.txt',
          fmShareDenyWrite or fmCreate);
        try
          placeholder := ' ';
          FileStrm.WriteBuffer(placeholder, 1);
        finally
          FileStrm.Free;
          FileStrm := nil;
        end;
      except
{$IFDEF DMC_TRACE}
        TraceFmt('FEMPTYDIR FAIL path=%s', [sFile]);
{$ENDIF}
      end;
      Continue;                          //该"文件"无数据体，直接进入下一个
    end;

    //目录
    { 关键性能修复：原版每个文件都 Writeln 刷屏，Windows 控制台输出极慢
      (尤其大量中文长路径)，会阻塞接收线程 → 确认超时 → 被发送端踢下线(0/1)
      → 发送端 TSender 退出 → FIFO 满 → 传输卡死。
      改为每 50 个文件才输出一次，兼顾可视性与吞吐。 }
    Inc(FDbgCount);
    if (FDbgCount mod 50) = 1 then
      Writeln(#13#10'Current: ', sFile);
    sDir := ExtractFileDir(sFile);
    if not DirectoryExists(LongPath(sDir)) then
      ForceDirectories(LongPath(sDir));

    { 文件数据 }
    FileStrm := TFileStream.Create(LongPath(sFile), fmShareDenyWrite or fmCreate);
    try
      lastSize := fileSize;
      while lastSize > 0 do
      begin
        dwBytes := FILE_IO_CHUNK;
        lpBuf := DMCDataReadWait(FFifo, dwBytes); //等待数据
        if (lpBuf = nil) then           //data end?
          Exit;

        if dwBytes > lastSize then
          dwBytes := lastSize;

        dwBytes := FileStrm.Write(lpBuf^, dwBytes);
        if Integer(dwBytes) <= 0 then
        begin
{$IFDEF DMC_TRACE}
          TraceFmt('FWARN writefail path=%s fileSize=%d lastSize=%d err=%d',
            [sFile, fileSize, lastSize, GetLastError]);
{$ENDIF}
          FileStrm.Free;
          FileStrm := nil;
          WarnAndStay('警告，写文件失败，接收已停止：' + SysErrorMessage(GetLastError));
          Exit;
        end;

        Dec(lastSize, dwBytes);
        DMCDataReaded(FFifo, dwBytes);
      end;
{$IFDEF DMC_TRACE}
      TraceFmt('FDONE fileSize=%d path=%s', [fileSize, fileName]);
{$ENDIF}

    finally
      if Assigned(FileStrm) then
      begin
        if FileStrm.Position <> fileSize then
        begin
          savedPos := FileStrm.Position;   { 先取数值，Free 后再读会 AV }
          FileStrm.Free;
          FileStrm := nil;
          { 删除半成品文件，避免留下损坏文件被误认为接收成功 }
          try
            SysUtils.DeleteFile(LongPath(sFile));
          except
          end;
          { v2.2 H2：不再 Halt(1) 强关接收端进程；红字警告 + 窗口常驻。
            WarnAndStay 内部会挂起直到 Terminated，故无需 Exit（finally 内也不允许 Exit）。 }
{$IFDEF DMC_TRACE}
          TraceFmt('FWARN sizemismatch path=%s saved=%d fileSize=%d',
            [sFile, savedPos, fileSize]);
{$ENDIF}
          WarnAndStay('警告，文件大小不符！' + IntToStr(savedPos) + '/' + IntToStr(fileSize) + '，接收已停止。');
        end
        else
        begin
          { 不再恢复文件属性（需在协议头加 attr 字段，会破坏与原版兼容） }
          FileStrm.Free;
          FileStrm := nil;
        end;
      end;
    end

  end;                                  // end while
  except
    on E: Exception do
    begin
{$IFDEF DMC_TRACE}
      TraceFmt('FEXCEPT class=%s msg=%s path=%s', [E.ClassName, E.Message, sFile]);
{$ENDIF}
      WarnAndStay('警告，写文件异常，接收已停止：' + E.Message);
    end;
  end;
end;

{ End }
end.

