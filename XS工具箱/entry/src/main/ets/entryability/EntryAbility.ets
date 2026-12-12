import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
    });
    try {
      const win = windowStage.getMainWindowSync();
      win.setWindowBackgroundColor('#26262A');
      win.setWindowLayoutFullScreen(true);
      win.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        statusBarContentColor: '#F2F2F4',
        navigationBarColor: '#00000000',
        navigationBarContentColor: '#F2F2F4'
      });
    } catch (e) {
    }
  }
}