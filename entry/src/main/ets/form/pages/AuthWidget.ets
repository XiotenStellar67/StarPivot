/**
 * [SP-FORM] 授权卡片。
 *
 * 为什么做成卡片而不是悬浮窗：SYSTEM_FLOAT_WINDOW 是系统级权限，第三方声明了
 * 连安装都过不去（设备会以 fail to verify pkcs7 或权限校验直接拒）。而卡片是
 * 系统合法机制，由桌面的 form 宿主托管 —— 应用进程被杀、任务卡被划掉，卡片
 * 都还在桌面上。这是「后台没有 UI 也想让人看见授权请求」唯一站得住的地方。
 *
 * 卡片还顺带解决保活：updateForm 会拉起应用进程取数，等于系统白送一个周期性
 * 唤醒，比自己开定时器可靠。
 *
 * 数据由 EntryFormAbility 通过 formBindingData 注入，这里用 LocalStorage 接。
 * 底层数据来自 auth-shared.json（跨进程共享文件）—— form 宿主是独立进程，
 * 走的还是 AuthStore 那套同步逻辑，不需要额外通道。
 */
let storage: LocalStorage = new LocalStorage();

@Entry(storage)
@Component
struct AuthWidget {
  @LocalStorageProp('pendingCount') pendingCount: number = 0;
  @LocalStorageProp('topCap') topCap: string = '';
  @LocalStorageProp('topCaller') topCaller: string = '';
  @LocalStorageProp('topReqId') topReqId: string = '';

  build() {
    Column() {
      Row() {
        Text('星枢')
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
        Blank()
        Text(this.pendingCount > 0 ? String(this.pendingCount) : '·')
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor(this.pendingCount > 0 ? '#1A1A1A' : '#8A8A8A')
          .backgroundColor(this.pendingCount > 0 ? '#FFD45E' : '#2A2A2E')
          .borderRadius(10)
          .padding({ left: 8, right: 8, top: 2, bottom: 2 })
      }
      .width('100%')

      Blank()

      if (this.pendingCount > 0) {
        Text('待授权')
          .fontSize(13)
          .fontColor('#FFD45E')
          .width('100%')
        Text(this.topCap.length > 0 ? this.topCap : '—')
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor('#FFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
        Text(this.topCaller)
          .fontSize(11)
          .fontColor('#9A9A9E')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
          .margin({ top: 2 })
      } else {
        Text('无待授权')
          .fontSize(15)
          .fontColor('#C8C8CC')
          .width('100%')
        Text('点开查看')
          .fontSize(11)
          .fontColor('#7A7A7E')
          .width('100%')
          .margin({ top: 2 })
      }
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .backgroundColor('#1C1C20')
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      // 卡片点击直接回授权页。router 动作由 form 宿主转成 startAbility。
      postCardAction(this, {
        action: 'router',
        abilityName: 'EntryAbility',
        params: {
          // 带上具体请求 id：主应用收到后直接定位这一条，不用猜
          fromCard: 'auth',
          requestId: this.topReqId,
          pendingCount: this.pendingCount
        }
      });
    })
  }
}
