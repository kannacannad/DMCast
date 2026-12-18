unit fileReader_u;

interface
uses
  Windows, SysUtils, Classes, Forms, Config_u, fileProtoc_u, FuncLib, HouLog_u;

const
  { 文件读写块：纯本地 IO，不影响网络协议(blockSize 仍为 1456) }
  FILE_IO_CHUNK = 64 * 1024;

type
  TFileReader = class;
  TOnFilePosition = procedure(Sender: TFileReader) of object;

  TFileReader = class(TThread)
  private
    FPath: string;
    FFifo: Pointer;

    FPosition: Int64;
    FFilePosition: Int64;
    FCurrentFile: string;

    FOnFilePosition: TOnFilePosition;
    FSkippedFiles: TStringList;         { 读取失败被跳过的文件，传输结束后汇总提示 }
  protected
    function ReadFile(fileName: string; sendName: string = ''): Boolean; // fileName=源相对路径, sendName=下发名(可含根前缀)
    function WriteEmptyDirMark(relDir: string): Boolean;  { 发送空目录标记 }
    function DirIsEmpty(fullDir: string): Boolean;        { 判断目录是否为空 }
    function ReadDirs(subDir: string; outPrefix: string): Boolean; // a\b\
    procedure Execute; override;
  public
    constructor Create(Path: string; lpFifo: Pointer);
    destructor Destroy; override;
    procedure Terminate; overload;

    property Position: Int64 read FPosition;
    property FilePosition: Int64 read FFilePosition;
    property CurrentFile: string read FCurrentFile;

    property OnFilePosition: TOnFilePosition read FOnFilePosition write FOnFilePosition;
    property SkippedFiles: TStringList read FSkippedFiles;
  end;

function GetDirectorySize(const Dir: string;
  var dwDirs, dwFiles: DWORD): Int64;
implementation
{$INCLUDE DMCSender.inc}



function GetDirectorySize(const Dir: string;
  var dwDirs, dwFiles: DWORD): Int64;
var
  Sr                : TSearchRec;
begin
  Result := 0;
  if FindFirst(Dir + '\*.*', faAnyFile, Sr) <> NO_ERROR then
    Exit;

  if (Sr.Name <> '.') and (Sr.Name <> '..') then
    if ((Sr.Attr and faDirectory) > 0) then
    begin
      Inc(dwDirs);
      Inc(Result, GetDirectorySize(Dir + '\' + Sr.Name, dwDirs, dwFiles));
    end
    else
    begin
      Inc(dwFiles);
      Inc(Result, Sr.FindData.nFileSizeHigh * $100000000 + Sr.FindData.nFileSizeLow);
    end;

  while FindNext(Sr) = NO_ERROR do
    if (Sr.Name <> '.') and (Sr.Name <> '..') then
      if ((Sr.Attr and faDirectory) > 0) then
      begin
        Inc(dwDirs);
        Inc(Result, GetDirectorySize(Dir + '\' + Sr.Name, dwDirs, dwFiles));
      end
      else
      begin
        Inc(dwFiles);
        Inc(Result, Sr.FindData.nFileSizeHigh * $100000000 + Sr.FindData.nFileSizeLow);
      end;

  FindClose(Sr);
end;

{ TFileReader }

constructor TFileReader.Create(Path: string; lpFifo: Pointer);
begin
  FPath := Path;
  { 目录路径(SHBrowseForFolder 返回无尾斜杠，如 D:\OBE)必须补 '\，
    否则 Execute 会把它当单文件用 TFileStream 打开 → "拒绝访问"。
    用 faDirectory 判断，不用 PathExists(目录也返回 True)。 }
  if (Length(FPath) > 0) and not (FPath[Length(FPath)] in ['\', '/'])
    and ((FileGetAttr(Path) and faDirectory) <> 0) then
    FPath := FPath + '\';

  FFifo := lpFifo;
  FSkippedFiles := TStringList.Create;
  inherited Create(True);
end;

destructor TFileReader.Destroy;
begin
  FSkippedFiles.Free;
  inherited;
end;

function TFileReader.ReadFile(fileName: string; sendName: string): Boolean;
var
  downName          : string;
  lpBuf             : PByte;
  dwBytes           : DWORD;
  fileInfo          : TFileInfo;
  FileStrm          : TFileStream;

  lastSize          : Int64;
begin
  Result := False;
  FileStrm := nil;
  { 打开源文件用 fileName（真实相对路径，不含根前缀）；
    写入协议头用 downName（含根前缀，接收端据此建 OBE\ 等顶层文件夹） }
  if sendName <> '' then
    downName := sendName
  else
    downName := fileName;
  try
    try
      FCurrentFile := FPath + fileName;
      if Assigned(FOnFilePosition) then
        FOnFilePosition(Self);

      FileStrm := TFileStream.Create(FCurrentFile, fmShareDenyWrite or fmOpenRead);

      { 文件信息 }
      dwBytes := SizeOf(TFInfoHead) + Length(downName) + 1;
      fileInfo.head.size := dwBytes;
      fileInfo.head.fileSize := FileStrm.Size;

      lpBuf := DMCDataWriteWait(FFifo, dwBytes); //等待数据缓冲区可写
      if (dwBytes = 0) or Terminated then
        Exit;

      //写入缓冲区
      Move(fileInfo.head, lpBuf^, SizeOf(TFInfoHead));
      Inc(lpBuf, SizeOf(TFInfoHead));
      StrPCopy(PChar(lpBuf), downName);
      DMCDataWrited(FFifo, fileInfo.head.size);

      { 文件数据 }
      lastSize := fileInfo.head.fileSize; //剩余大小
      while not Terminated and (lastSize > 0) do
      begin
        dwBytes := FILE_IO_CHUNK;
        lpBuf := DMCDataWriteWait(FFifo, dwBytes); //等待数据缓冲区可写
        if (dwBytes = 0) or Terminated then
          Break;

        dwBytes := FileStrm.Read(lpBuf^, dwBytes);
        Assert(Integer(dwBytes) > 0, 'file read < 0!!!');

        Dec(lastSize, dwBytes);
        DMCDataWrited(FFifo, dwBytes);
      end;

      Result := lastSize = 0;           // data end ?
    finally
      if Assigned(FileStrm) then
        FileStrm.Free;
    end;
  except
    { 单个文件打不开不应中断整批传输，更不能用模态弹窗阻塞发送线程。
      原版用 MB_ABORTRETRYIGNORE 弹窗，遇到源目录里损坏/乱码文件名时会
      卡死整个传输，改为：记录日志 + 跳过该文件继续。 }
    on e: Exception do
    begin
      _OutLog2(llError, '跳过无法读取的文件: ' + fileName + ' -> ' + e.Message);
      if FSkippedFiles.IndexOf(fileName) < 0 then
        FSkippedFiles.Add(fileName);    { 汇总，传输结束后提示用户 }
      Result := True;                   { 视为已处理，继续下一个文件 }
    end;
  end;
end;

function TFileReader.DirIsEmpty(fullDir: string): Boolean;
var
  Sr: TSearchRec;
begin
  Result := True;
  if FindFirst(fullDir + '*.*', faAnyFile, Sr) <> NO_ERROR then
    Exit;
  try
    repeat
      if (Sr.Name <> '.') and (Sr.Name <> '..') then
      begin
        Result := False;
        Exit;
      end;
    until FindNext(Sr) <> NO_ERROR;
  finally
    FindClose(Sr);
  end;
end;

function TFileReader.WriteEmptyDirMark(relDir: string): Boolean;
var
  lpBuf     : PByte;
  dwBytes   : DWORD;
  fileInfo  : TFileInfo;
  markName  : string;
begin
  Result := False;
  { 空目录标记 = fileSize=0 且文件名以 '\' 结尾（不新增结构字段，与原版兼容） }
  markName := relDir;
  if (Length(markName) = 0) or (markName[Length(markName)] <> '\') then
    markName := markName + '\';
  dwBytes := SizeOf(TFInfoHead) + Length(markName) + 1;
  fileInfo.head.size := dwBytes;
  fileInfo.head.fileSize := 0;           // 空标记无数据体
  lpBuf := DMCDataWriteWait(FFifo, dwBytes);
  if (dwBytes = 0) or Terminated then
    Exit;
  Move(fileInfo.head, lpBuf^, SizeOf(TFInfoHead));
  Inc(lpBuf, SizeOf(TFInfoHead));
  StrPCopy(PChar(lpBuf), markName);
  DMCDataWrited(FFifo, fileInfo.head.size);
  Result := True;
end;

function TFileReader.ReadDirs(subDir: string; outPrefix: string): Boolean;
var
  Sr                : TSearchRec;
  fullSub           : string;
begin
  { subDir   : 相对 FPath 的遍历路径（用于 FindFirst）
    outPrefix: 下发时的顶层目录前缀（如 'OBE\'），让接收端先建出同名根文件夹 }
  Result := True;
  if FindFirst(FPath + subDir + '*.*', faAnyFile, Sr) <> NO_ERROR then
    Exit;

  if (Sr.Name <> '.') and (Sr.Name <> '..') then
    if ((Sr.Attr and faDirectory) > 0) then
    begin
      fullSub := FPath + subDir + Sr.Name + '\';
      if DirIsEmpty(fullSub) then         { 空目录也下发 }
        Result := WriteEmptyDirMark(outPrefix + subDir + Sr.Name + '\')
      else
        Result := ReadDirs(subDir + Sr.Name + '\', outPrefix);
    end
    else
      Result := ReadFile(subDir + Sr.Name, outPrefix + subDir + Sr.Name);

  while Result and (FindNext(Sr) = NO_ERROR) do
    if (Sr.Name <> '.') and (Sr.Name <> '..') then
      if ((Sr.Attr and faDirectory) > 0) then
      begin
        fullSub := FPath + subDir + Sr.Name + '\';
        if DirIsEmpty(fullSub) then       { 空目录也下发 }
          Result := WriteEmptyDirMark(outPrefix + subDir + Sr.Name + '\')
        else
          Result := ReadDirs(subDir + Sr.Name + '\', outPrefix);
      end
      else
        Result := ReadFile(subDir + Sr.Name, outPrefix + subDir + Sr.Name);

  FindClose(Sr);
end;

procedure TFileReader.Execute;
var
  s                 : string;
begin
  if Terminated then
    Exit;

  if (Length(FPath) = 0) or (FPath[Length(FPath)] <> '\') then  //单文件(无尾斜杠)
  begin
    s := FPath;
    FPath := ExtractFilePath(s);
    ReadFile(Copy(s, Length(FPath) + 1, MaxInt));
  end
  { 目录模式：先下发源头文件夹本身的名字，再进它内部。
    否则接收端会把 OBE 里的内容直接铺到目标盘根，丢掉 "OBE" 这层。
    例如 D:\OBE\a\b.txt -> 相对路径变为 OBE\a\b.txt，接收端会创建 OBE 目录。 }
  else
  begin
    { 根文件夹名作为接收端的顶层目录前缀（如 OBE\）：
      D:\OBE\a\b.txt -> 接收端相对路径 OBE\a\b.txt，会先建出 OBE 文件夹。 }
    s := ExtractFileName(ExcludeTrailingPathDelimiter(FPath));
    if s <> '' then
    begin
      s := s + '\';
      WriteEmptyDirMark(s);            { 保证根文件夹本身一定被创建 }
    end;
    ReadDirs('', s);                   { 从根目录内容遍历，下发时加上前缀 }
  end;

  //End

  DMCDataWrited(FFifo, 0);
end;

procedure TFileReader.Terminate;
begin
  inherited Terminate;
  { 先置终止标志（Execute 内每步都会检查 Terminated 并退出），
    再写结束标记唤醒阻塞的写等待，这样不必等整批文件都写进 FIFO。 }
  DMCDataWrited(FFifo, 0);
  Resume;
  WaitFor;
end;

{ End }

end.

