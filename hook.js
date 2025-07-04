/*
 * EVP_DecryptUpdate 핸들러 - 감지만 수행, 처리는 Python에서
 */

try {
    var framework = Module.load("/Applications/YES24_eBook.app/Contents/Frameworks/UnDrmClientFramework.framework/Versions/A/UnDrmClientFramework");
    var addr = framework.getExportByName("EVP_DecryptUpdate");
    
    if (addr) {
        Interceptor.attach(addr, {
            onEnter: function (args) {
                this.out = args[1];
                this.outlen = args[2];
                this.inputLen = args[4].toInt32();
            },
            
            onLeave: function (retval) {
                if (retval.toInt32() === 1) {
                    try {
                        var outputLength = this.outlen.readU32();
                        if (outputLength > 0) {
                            var data = this.out.readByteArray(outputLength);
                            
                            // Python으로 데이터 전송
                            send({
                                event: "decrypted_data",
                                size: outputLength
                            }, data);
                        }
                    } catch (e) {
                        // 무시
                    }
                }
            }
        });
    }
} catch (e) {
    // 무시
}