from pathlib import Path
from zipfile import ZipFile,ZIP_DEFLATED
here=Path(__file__).resolve().parent
root=here.parents[2]
files=[here/f for f in ['AutoApp.swift','AutoTransport.swift','给Codex.txt','check_auto.py']]+[here.parent/f for f in ['prepare.py','verify.py']]+[root/'Mobile/CloudEditorCommit.swift']+[root/'PromptDock'/f for f in ['Models/Prompt.swift','Models/PromptCategory.swift','Models/Phase1Models.swift','Shared/PromptTemplate.swift','Services/DataSafety.swift','ViewModels/PromptViewModel.swift','Services/PromptSearchService.swift','Shared/WidgetPromptSnapshot.swift']]
out=root.parents[1]/'artifacts/PD-Offline-01.zip'
with ZipFile(out,'w',ZIP_DEFLATED) as z:
    for f in files:z.write(f,'PD-Offline-01/'+f.name)
with ZipFile(out) as z:print(out,z.testzip(),len(z.namelist()))
