{
  MyClasses.pas - reconstructed unit (original private lib not shipped).

  Used by DMCReceiver_u, RecvData_u, DMCSender_u, SendData_u, fileReceiver_u.
  The original unit re-exported the standard Delphi TThread class. This
  reconstruction aliases Classes.TThread so all existing 'TThread' references
  compile unchanged under Delphi 7.
}
unit MyClasses;

interface
uses Classes;

type
  TThread = Classes.TThread;

implementation

end.
