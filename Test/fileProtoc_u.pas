unit fileProtoc_u;

interface
uses
  Windows;

type
  { v2.0：必须与原版完全一致 12 字节。
    新增字段会改变协议头大小 → 与原版收发端字节错位 → 传输中途归零。
    空目录标记改用 "fileSize=0 且 fileName 以 '\' 结尾"，不占额外字节。 }
  TFInfoHead = packed record
    size: Integer;                      //FileInfo大小
    fileSize: Int64;                    // 文件大小
  end;

  TFileInfo = packed record
    head: TFInfoHead;
    fileName: array[0..0] of AnsiChar;  // soft/t.rar
  end;
  PFileInfo = ^TFileInfo;

implementation

end.