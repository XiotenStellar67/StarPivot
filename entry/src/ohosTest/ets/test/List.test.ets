import { describe, expect, it } from '@ohos/hypium';
import { removeQuietly, writeTextAtomic, BackgroundStatus, isOnline, ONLINE_WINDOW_MS } from '../../../main/ets/common/BackgroundSpec';

/**
 * 工作模块自带的单元测试。
 *
 * 这里刻意只测「纯逻辑 + 文件原子写」这类不依赖设备状态的东西：
 * 判活窗口算错会让界面永远显示离线（或者永远假装在线），是这套机制里
 * 最容易写错、也最容易测的一段。
 */
export default function testsuite() {
  describe('BackgroundSpec', () => {
    it('isOnline_心跳新鲜且running', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      st.heartbeatAt = 10000;
      expect(isOnline(st, 10000 + ONLINE_WINDOW_MS)).assertTrue();
    });

    it('isOnline_心跳过期判离线', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      st.heartbeatAt = 10000;
      expect(isOnline(st, 10000 + ONLINE_WINDOW_MS + 1)).assertFalse();
    });

    it('isOnline_时间回拨判离线', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      st.heartbeatAt = 20000;
      expect(isOnline(st, 10000)).assertFalse();
    });

    it('isOnline_没有心跳判离线', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      expect(isOnline(st, 10000)).assertFalse();
    });

    it('isOnline_已过会话截止判离线', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      st.heartbeatAt = 10000;
      st.expiresAt = 10500;
      expect(isOnline(st, 10600)).assertFalse();
    });

    it('isOnline_不限时会话只看心跳', 0, () => {
      const st: BackgroundStatus = new BackgroundStatus();
      st.running = true;
      st.heartbeatAt = 10000;
      st.expiresAt = 0;
      expect(isOnline(st, 10200)).assertTrue();
    });
  });
}
