defineHandler({
  onEnter(log, args, state) {
    log(`EVP_DecryptInit_ex 호출됨: ctx=${args[0]}, type=${args[1]}, impl=${args[2]}, key=${args[3]}, iv=${args[4]}`);

    // 암호화 키 캡처
    if (!args[3].isNull()) {
      try {
        for (let keySize of [16, 24, 32]) {
          try {
            const keyData = args[3].readByteArray(keySize);
            if (keyData) {
              const hex = Array.from(new Uint8Array(keyData)).map(b => b.toString(16).padStart(2, '0')).join('');
              const ascii = Array.from(new Uint8Array(keyData)).map(b => (b >= 32 && b <= 126) ? String.fromCharCode(b) : '.').join('');
              log(`[KEY] (${keySize} 바이트): ${hex} | ASCII: ${ascii}`);
              break;
            }
          } catch (e) {}
        }
      } catch (e) {
        log(`[키 읽기 오류] ${e.message}`);
      }
    }

    // IV 캡처
    if (!args[4].isNull()) {
      try {
        const ivData = args[4].readByteArray(16);
        if (ivData) {
          const hex = Array.from(new Uint8Array(ivData)).map(b => b.toString(16).padStart(2, '0')).join('');
          log(`[IV] (16 바이트): ${hex}`);
        }
      } catch (e) {
        log(`[IV 읽기 오류] ${e.message}`);
      }
    }

    state.ctx = args[0];
  },

  onLeave(log, retval, state) {
    log(`EVP_DecryptInit_ex 반환값: ${retval}`);
  }
});