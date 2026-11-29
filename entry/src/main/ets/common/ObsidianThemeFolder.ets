// Bridge the Appearance and Community plugins folder buttons in the WebView.
export function themeFolderScript(origin: string, local: boolean): string {
  return `(function(expectedOrigin, local){
    if (location.origin.toLowerCase() !== expectedOrigin || window.__vtThemeFolderInstalled) return;
    window.__vtThemeFolderInstalled = true;

    function install(app) {
      if (!app || app.__vtThemeFolder || typeof app.openWithDefaultApp !== 'function') return;
      var openWithDefaultApp = app.openWithDefaultApp;
      app.openWithDefaultApp = function(path) {
        var configDir = this.vault && this.vault.configDir || '.obsidian';
        var label = path === configDir + '/themes' ? '主题目录' :
          path === configDir + '/plugins' ? '第三方插件目录' : '';
        if (!label) return openWithDefaultApp.apply(this, arguments);
        var id = window.__currentVaultId || '';
        if (local && id && window.vtClip && typeof window.vtClip.openSettingsFolder === 'function') {
          window.vtClip.openSettingsFolder(path, id);
        } else {
          var message = local ? '当前笔记库的' + label + '暂时无法打开' : label + '位于远程服务器，请在服务器上打开';
          try {
            var Notice = window.require('obsidian').Notice;
            new Notice(message);
          } catch (e) { window.alert(message); }
        }
        return Promise.resolve('');
      };
      app.__vtThemeFolder = true;
    }
    install(window.app);
    setTimeout(function() { install(window.app); }, 1500);
    setTimeout(function() { install(window.app); }, 4000);
  })(${JSON.stringify(origin.toLowerCase())},${local});`;
}
