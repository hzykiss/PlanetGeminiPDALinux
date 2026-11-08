// 会话菜单：长按电源键（keyd 的 timeout(esc,1000,command(gemini-powermenu))）弹出。
//
// 为什么不用 /usr/bin/plasma-shutdown：Plasma 6.8.2 里它是个空壳——进程跑起来、
// 占住 org.kde.Shutdown 这个总线名，但**从不创建窗口**（2026-11-08 实测：实例活了 6
// 小时、截图里什么都没有）；而且它一旦占住名字，后面每次激活都以
// "already registered; quitting" 退出，表现就是"长按电源键偶尔没反应"。
//
// 这个文件由 /usr/local/bin/gemini-powermenu 用 qml6 起来；选择结果通过退出码交回
// 给那个 shell 包装器（10=关机 11=重启 12=注销 0=取消），所以 QML 里不需要启动进程。
//
// 键盘：上下选、回车执行、Esc 取消（这台机器的 Fn 层也出方向键/Esc，所以必须支持）；
// 触屏：直接点按钮。
import QtQuick
import QtQuick.Layouts
import QtQuick.Controls as QQC2

QQC2.ApplicationWindow {
    id: root
    visible: true
    visibility: Window.FullScreen
    color: "#a6000000"
    title: "会话"
    flags: Qt.Window | Qt.FramelessWindowHint

    property int current: 0
    readonly property var actions: [
        { label: "关机", code: 10, icon: "system-shutdown" },
        { label: "重启", code: 11, icon: "system-reboot" },
        { label: "注销", code: 12, icon: "system-log-out" },
        { label: "取消", code: 0,  icon: "dialog-cancel" }
    ]

    function choose(code) {
        Qt.exit(code)
    }
    function move(delta) {
        current = (current + delta + actions.length) % actions.length
    }

    // 所有按键都在这里处理，不依赖 Qt Quick Controls 的焦点链
    Item {
        id: keyCatcher
        anchors.fill: parent
        focus: true
        Keys.onPressed: function (event) {
            switch (event.key) {
            case Qt.Key_Up:    root.move(-1); event.accepted = true; break
            case Qt.Key_Down:  root.move(1);  event.accepted = true; break
            case Qt.Key_Left:  root.move(-1); event.accepted = true; break
            case Qt.Key_Right: root.move(1);  event.accepted = true; break
            case Qt.Key_Return:
            case Qt.Key_Enter:
            case Qt.Key_Space:
                root.choose(root.actions[root.current].code); event.accepted = true; break
            case Qt.Key_Escape:
                root.choose(0); event.accepted = true; break
            }
        }
    }

    Component.onCompleted: keyCatcher.forceActiveFocus()
    onActiveChanged: if (active) keyCatcher.forceActiveFocus()

    QQC2.Pane {
        anchors.centerIn: parent
        width: Math.min(parent.width * 0.8, 620)
        padding: 24

        ColumnLayout {
            anchors.fill: parent
            spacing: 14

            QQC2.Label {
                Layout.fillWidth: true
                horizontalAlignment: Text.AlignHCenter
                text: "会话"
                font.pointSize: 20
                font.bold: true
            }

            Repeater {
                model: root.actions
                delegate: QQC2.Button {
                    required property int index
                    required property var modelData
                    Layout.fillWidth: true
                    Layout.preferredHeight: 76
                    text: modelData.label
                    icon.name: modelData.icon
                    font.pointSize: 15
                    // 选中行用实底高亮：只看 hover/focus 的话根本分不清选的是哪一个
                    background: Rectangle {
                        radius: 6
                        color: root.current === index ? "#cfe3ff" : "#f7f7f7"
                        border.width: root.current === index ? 2 : 1
                        border.color: root.current === index ? "#3b82f6" : "#d0d0d0"
                    }
                    onClicked: root.choose(modelData.code)
                }
            }
        }
    }
}
