unit fileWriter_u;

interface
uses
  Windows, SysUtils, Classes, Config_u, fileProtoc_u;

const
  { 文件读写块：纯本地 IO，不影响网络协议(blockSize 仍为 1456) }
  FILE_IO_CHUNK = 64 * 1024;

{ 红色警告文字（接收端控制台界面），供 fileReceiver_u 调用 }
procedure WritelnWarnRed(const s: string);

type
  TFileWriter = class(TThread)
  private
    FPath: string;
    FFifo: Pointer;
    FDbgCount: Integer;                 { 已处理文件计数，用于限制刷屏频率 }
    { v2.0 H2：致命错误时红字警告并保持窗口常驻，不 Halt 强关进程 }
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

{ TFileWriter }

procedure TFileWriter.WarnAndStay(const s: string);
begin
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
label
  __readhead;
begin
  driveChecked := False;
  useFallback := False;
  FDbgCount := 0;
  while True do                         //确保缓冲区数据完全写入
  begin
    { 文件信息 }
    dwBytes := SizeOf(TFInfoHead);
    __readhead:
    lpBuf := DMCDataReadWait(FFifo, dwBytes); //等待数据
    if (lpBuf = nil) then               //data end?
      Exit;

    if dwBytes < PFileInfo(lpBuf)^.head.size then
    begin
      dwBytes := PFileInfo(lpBuf)^.head.size;
      goto __readhead;
    end
    else
    begin                               //得到信息头
      { 关键：所有字段必须在 DMCDataReaded 之前取完并复制到局部变量，
        因为之后缓冲区会被回收复用。 }
      fileSize := PFileInfo(lpBuf)^.head.fileSize;
      fileName := PChar(@PFileInfo(lpBuf)^.fileName);   { 深拷贝，脱离缓冲区 }
      DMCDataReaded(FFifo, PFileInfo(lpBuf)^.head.size);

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
    end;

    { 空目录标记 = fileSize=0 且文件名以 '\' 结尾（与原版结构兼容） }
    if (fileSize = 0) and (Length(fileName) > 0)
      and (fileName[Length(fileName)] = '\') then
    begin
      { sFile 已在上方按"指定盘/回退默认目录"算好，此处直接沿用，保持一致 }
      { 关键：ForceDirectories 对尾部反斜杠在 Delphi7 下会失败，必须去掉 }
      while (Length(sFile) > 3) and (sFile[Length(sFile)] in ['\', '/']) do
        SetLength(sFile, Length(sFile) - 1);
      if not DirectoryExists(sFile) then
        ForceDirectories(sFile);
      { 用户方案：空目录内写 1 字节占位文件，使其不为空，避免"空目录无法下发" }
      try
        FileStrm := TFileStream.Create(sFile + '\_空目录占位.txt',
          fmShareDenyWrite or fmCreate);
        try
          placeholder := ' ';
          FileStrm.WriteBuffer(placeholder, 1);
        finally
          FileStrm.Free;
          FileStrm := nil;
        end;
      except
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
    if not DirectoryExists(sDir) then
      ForceDirectories(sDir);

    { 文件数据 }
    FileStrm := TFileStream.Create(sFile, fmShareDenyWrite or fmCreate);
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
          FileStrm.Free;
          FileStrm := nil;
          WarnAndStay('警告，写文件失败，接收已停止：' + SysErrorMessage(GetLastError));
          Exit;
        end;

        Dec(lastSize, dwBytes);
        DMCDataReaded(FFifo, dwBytes);
      end;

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
            SysUtils.DeleteFile(sFile);
          except
          end;
          { v2.0 H2：不再 Halt(1) 强关接收端进程；红字警告 + 窗口常驻。
            WarnAndStay 内部会挂起直到 Terminated，故无需 Exit（finally 内也不允许 Exit）。 }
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
end;

{ End }
end.

