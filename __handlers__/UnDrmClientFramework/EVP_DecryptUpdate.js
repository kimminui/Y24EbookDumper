function humanReadableSize(bytes) {
  if (bytes >= 1024 * 1024)
    return (bytes / (1024 * 1024)).toFixed(2) + ' MB';
  if (bytes >= 1024)
    return (bytes / 1024).toFixed(2) + ' KB';
  return bytes + ' Bytes';
}

function hasPDFHeader(bytes) {
  return (
    bytes[0] === 0x25 && // %
    bytes[1] === 0x50 && // P
    bytes[2] === 0x44 && // D
    bytes[3] === 0x46    // F
  );
}

defineHandler({
  onEnter(log, args, state) {
    log(`EVP_DecryptUpdate 호출됨: ctx=${args[0]}, out=${args[1]}, outl=${args[2]}, in=${args[3]}, inl=${args[4]}`);

    const inputLength = args[4].toInt32();
    log(`[입력] 길이: ${humanReadableSize(inputLength)}`);

    if (!args[3].isNull() && inputLength > 0) {
      try {
        const bytesToPreview = 32
        const bytesToRead = Math.min(inputLength, bytesToPreview);
        const inputData = args[3].readByteArray(bytesToRead);
        if (inputData) {
          const hexString = Array.from(new Uint8Array(inputData)).map(b => b.toString(16).padStart(2, '0')).join('');
          log(`[암호화 데이터] ${hexString}${inputLength > bytesToPreview ? '...' : ''}`);
        }
      } catch (e) {
        log(`[암호화 데이터 읽기 오류] ${e.message}`);
      }
    }

    state.ctx = args[0];
    state.outPtr = args[1];
    state.outlPtr = args[2];
    state.inputLength = inputLength;
  },

  onLeave(log, retval, state) {
    log(`EVP_DecryptUpdate 반환값: ${retval}`);

    if (retval.toInt32() === 1 && state.outPtr && state.outlPtr) {
      try {
        const outputLength = state.outlPtr.readInt();
        log(`[출력] 길이: ${humanReadableSize(outputLength)}`);

        if (outputLength > 0) {
          const outputData = state.outPtr.readByteArray(outputLength);
          const uint8Array = new Uint8Array(outputData);

          // 로그 미리보기
          const bytesToPreview = 32;
          const bytesToRead = Math.min(outputLength, bytesToPreview);
          const previewData = uint8Array.slice(0, bytesToRead);
          const hexString = Array.from(previewData).map(b => b.toString(16).padStart(2, '0')).join('');
          const asciiString = Array.from(previewData).map(b => (b >= 32 && b <= 126) ? String.fromCharCode(b) : '.').join('');
          log(`[복호화 데이터 HEX] ${hexString}${outputLength > bytesToPreview ? '...' : ''}`);
          log(`[복호화 데이터 ASCII] ${asciiString}${outputLength > bytesToPreview ? '...' : ''}`);

          // 디렉토리 설정
          const timestamp = Date.now();
          const dir = '/Users/gimmin-ui/Library/Containers/com.yes24.macEBook/Data/';
  
          // PDF 헤더 확인
          if (hasPDFHeader(uint8Array)) { 
            log(`[+] PDF 헤더 감지됨! 크기: ${outputLength} 바이트`);

            const pdf_path = `${dir}decrypted_${timestamp}.pdf`;

            try {
              const pdf_file = new File(pdf_path, "wb");
              pdf_file.write(outputData);
              const fileSize = pdf_file.seek(0, 2);
              pdf_file.close();
              log(`[!] 성공! PDF가 저장되었습니다: ${pdf_path} (${fileSize} 바이트)`);

            } catch (saveError) {
              log(`[!] PDF 저장 실패: ${saveError.message}`);

              // 백업 메모리 덤프 저장
              const fallback = `/tmp/decrypted_dump_${timestamp}.bin`;
              try {
                const dumpFile = new File(fallback, "wb");
                dumpFile.write(outputData);
                dumpFile.close();
                log(`[!] 메모리 덤프가 저장됨: ${fallback}`);
              } catch (dumpErr) {
                log(`[!] 치명적: 덤프 저장도 실패 → ${dumpErr.message}`);
              }
            }
          }
        }
      } catch (e) {
        log(`[복호화 데이터 처리 오류] ${e.message}`);
      }
    }
  }
});