#!/usr/bin/env python3
"""Render HomePad on a computer (no tablet needed) against test/mock_ha.py, and save a screenshot of each tab.
   pip install PySide6
   python3 test/mock_ha.py config.example.qml &   then   python3 test/preview.py [config.qml]
Screenshots land in test/out/. The config's url/token are pointed at the mock automatically."""
import os, re, sys, tempfile
import subprocess
from PySide6.QtCore import QUrl, QTimer, QEventLoop, QResource, QMetaObject, Q_ARG
from PySide6.QtGui import QGuiApplication
from PySide6.QtQuick import QQuickView
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.dirname(HERE)
cfg = open(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "config.example.qml")).read()
cfg = re.sub(r'property string url: "[^"]*"', 'property string url: "http://127.0.0.1:8124"', cfg)
cfg = re.sub(r'property string token: "[^"]*"', 'property string token: "TESTTOKEN"', cfg)
cfg = cfg.replace('"PASTE_OPENROUTER_KEY"', '"sk-demo"')   # shows the handwriting strip (nothing is sent)
cfg = re.sub(r'property string routerUrl: "[^"]*"', 'property string routerUrl: "http://127.0.0.1:8124/"', cfg)
tmp = tempfile.mkdtemp(); open(os.path.join(tmp, "config.qml"), "w").write(cfg)
os.environ.setdefault("QML_XHR_ALLOW_FILE_READ", "1"); os.environ.setdefault("QML_XHR_ALLOW_FILE_WRITE", "1")
app = QGuiApplication(sys.argv)
subprocess.run([os.path.join(ROOT, "build.sh")], check=True, stdout=subprocess.DEVNULL)
QResource.registerResource(os.path.join(ROOT, "build/homepad/resources.rcc"))
v = QQuickView(); v.setResizeMode(QQuickView.SizeRootObjectToView); v.resize(1404, 1872)
warn = []; v.engine().warnings.connect(lambda ws: warn.extend(w.toString() for w in ws))
v.setSource(QUrl.fromLocalFile(os.path.join(ROOT, "app/ui/main.qml")))
if v.status() != QQuickView.Ready: sys.exit("QML errors: %s" % [e.toString() for e in v.errors()])
root = v.rootObject(); root.setProperty("appDir", QUrl.fromLocalFile(tmp + "/").toString()); v.show()
def wait(ms): l = QEventLoop(); QTimer.singleShot(ms, l.quit); l.exec()
out = os.path.join(HERE, "out"); os.makedirs(out, exist_ok=True)
wait(3000)
for page in ["home", "today", "lists", "cinema", "buses"]:
    root.setProperty("page", page)
    if page == "cinema": QMetaObject.invokeMethod(root, "enterCinema")
    if page == "lists": QMetaObject.invokeMethod(root, "refreshList", Q_ARG("QVariant", ""))
    wait(2500); v.grabWindow().save(os.path.join(out, page + ".png"))
print("status:", root.property("status"))
print("saved:", ", ".join(sorted(os.listdir(out))))
print("QML warnings:", warn[:10] or "none")
