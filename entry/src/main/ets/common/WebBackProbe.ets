// ArkWeb may report a result after the native back fallback has already run.
// Keep one completion per gesture and invalidate it when the document/page changes.
export class WebBackProbe {
  private epoch: number = 0;
  private timer: number = -1;

  cancel(): void {
    this.epoch++;
    if (this.timer !== -1) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  run(probe: (done: (handled: boolean) => void) => void, complete: (handled: boolean) => void): void {
    this.cancel();
    const epoch = this.epoch;
    const finish = (handled: boolean): void => {
      if (epoch !== this.epoch) { return; }
      this.cancel();
      complete(handled);
    };
    this.timer = setTimeout(() => { finish(false); }, 400);
    try {
      probe(finish);
    } catch (err) {
      finish(false);
    }
  }
}

export const NOTE_BACK_SCRIPT: string = "(function(){var p=document.getElementById('vt-srv-panel');if(p&&p.getAttribute('data-open')==='true'){window.__vtSrvClose&&window.__vtSrvClose();return '1';}var h=document.querySelector('.modal-container,.modal-bg,.modal,.suggestion-container,.suggestion,.menu,.prompt,.dropdown-menu,.notice');if(h){var o={key:'Escape',code:'Escape',keyCode:27,which:27,bubbles:true,cancelable:true};document.dispatchEvent(new KeyboardEvent('keydown',o));document.dispatchEvent(new KeyboardEvent('keyup',o));return '1';}return '0';})()";
