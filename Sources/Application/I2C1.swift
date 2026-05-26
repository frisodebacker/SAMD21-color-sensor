//
//  I2C1.swift
//  SAMD21E
//

// SERCOM1 I2C master for the QT Py SAMD21 STEMMA QT connector.
//
// PA16 - SDA (SERCOM1 PAD0, mux C)
// PA17 - SCL (SERCOM1 PAD1, mux C)

enum I2C1 {

    enum TransferError: UInt8 {
        case none
        case notConfigured
        case timeout
        case busBusy
        case addressNack
        case dataNack
        case busError
        case arbitrationLost
    }

    static var isReady: Bool { configureDone }
    static var lastError: TransferError = .none

    private static let clockFrequency: UInt32 = 48_000_000
    private static let defaultBaudrate: UInt32 = 100_000
    private static let riseTimeNanoseconds: UInt32 = 125
    private static let timeoutIterations: UInt32 = 200_000
    private static let dataRegisterAddress: UInt = SERCOM1_BASE + 0x28

    private static var configureDone: Bool = false

    @discardableResult
    static func configure(baudrate: UInt32 = defaultBaudrate) -> Bool {
        if configureDone { return true }

        PowerManager.portClockEnable = true
        GPIO.PORTA.configureForPeripheral(pin: 16, function: .c, inputEnable: true)
        GPIO.PORTA.configureForPeripheral(pin: 17, function: .c, inputEnable: true)

        enableGenericClocks()

        SERCOM1.I2CM.enable = false
        guard waitUntil({ !SERCOM1.I2CM.syncbusyEnable }) else { return fail(.timeout) }

        SERCOM1.I2CM.swrst = true
        guard waitUntil({ !SERCOM1.I2CM.syncbusySWRST && !SERCOM1.I2CM.swrst }) else { return fail(.timeout) }

        SERCOM1.I2CM.controlA =
            (UInt32(0x5) << 2) |   // MODE: I2C master.
            (UInt32(0x3) << 20)    // SDAHOLD: 300-600 ns hold time.
        SERCOM1.I2CM.ctrlb = 0
        guard waitUntil({ !SERCOM1.I2CM.sysop }) else { return fail(.timeout) }

        SERCOM1.I2CM.baud = baudValue(for: baudrate)

        SERCOM1.I2CM.enable = true
        guard waitUntil({ !SERCOM1.I2CM.syncbusyEnable }) else { return fail(.timeout) }

        SERCOM1.I2CM.busstate = 1 // Force idle after enabling master mode.
        guard waitUntil({ !SERCOM1.I2CM.sysop }) else { return fail(.timeout) }

        configureDone = true
        lastError = .none
        return true
    }

    @discardableResult
    static func writeByte(to address: UInt8, _ byte: UInt8, stop: Bool = true) -> Bool {
        guard start(address: address, read: false) else { return false }
        guard send(byte) else {
            stopAfterFailure()
            return false
        }
        if stop { return sendStop() }
        lastError = .none
        return true
    }

    @discardableResult
    static func writeRegister(to address: UInt8, register: UInt8, value: UInt8) -> Bool {
        guard start(address: address, read: false) else { return false }
        guard send(register) else {
            stopAfterFailure()
            return false
        }
        guard send(value) else {
            stopAfterFailure()
            return false
        }
        return sendStop()
    }

    static func readByte(from address: UInt8) -> UInt8? {
        var value: UInt8 = 0
        var count = 0
        withUnsafeMutablePointer(to: &value) { pointer in
            let buffer = UnsafeMutableBufferPointer(start: pointer, count: 1)
            count = read(from: address, into: buffer)
        }
        return count == 1 ? value : nil
    }

    static func readRegister(from address: UInt8, register: UInt8) -> UInt8? {
        var value: UInt8 = 0
        var count = 0
        withUnsafeMutablePointer(to: &value) { pointer in
            let buffer = UnsafeMutableBufferPointer(start: pointer, count: 1)
            count = readRegister(from: address, register: register, into: buffer)
        }
        return count == 1 ? value : nil
    }

    @discardableResult
    static func write(to address: UInt8, bytes: UnsafeBufferPointer<UInt8>, stop: Bool = true) -> Bool {
        guard start(address: address, read: false) else { return false }

        var index = 0
        while index < bytes.count {
            guard send(bytes[index]) else {
                stopAfterFailure()
                return false
            }
            index += 1
        }

        if stop { return sendStop() }
        lastError = .none
        return true
    }

    @discardableResult
    static func read(from address: UInt8, into buffer: UnsafeMutableBufferPointer<UInt8>, stop: Bool = true) -> Int {
        if buffer.count == 0 {
            lastError = .none
            return 0
        }

        guard start(address: address, read: true) else { return 0 }

        var index = 0
        while index < buffer.count {
            guard waitForReadByte() else {
                stopAfterFailure()
                return index
            }

            buffer[index] = readData()
            index += 1

            if index < buffer.count {
                SERCOM1.I2CM.ackact = false
                SERCOM1.I2CM.cmd = 2 // ACK current byte and read the next byte.
                guard waitUntil({ !SERCOM1.I2CM.sysop }) else {
                    sendStop()
                    _ = fail(.timeout)
                    return index
                }
            }
        }

        SERCOM1.I2CM.ackact = true
        if stop {
            _ = sendStop()
        } else {
            lastError = .none
        }
        return index
    }

    @discardableResult
    static func readRegister(
        from address: UInt8,
        register: UInt8,
        into buffer: UnsafeMutableBufferPointer<UInt8>
    ) -> Int {
        guard start(address: address, read: false) else { return 0 }
        guard send(register) else {
            stopAfterFailure()
            return 0
        }
        return read(from: address, into: buffer)
    }

    @discardableResult
    static func writeThenRead(
        to address: UInt8,
        write writeBytes: UnsafeBufferPointer<UInt8>,
        read readBytes: UnsafeMutableBufferPointer<UInt8>
    ) -> Int {
        guard write(to: address, bytes: writeBytes, stop: false) else { return 0 }
        return read(from: address, into: readBytes)
    }

    @discardableResult
    static func sendStop() -> Bool {
        SERCOM1.I2CM.cmd = 3
        guard waitUntil({ !SERCOM1.I2CM.sysop }) else { return fail(.timeout) }
        lastError = .none
        return true
    }

    private static func stopAfterFailure() {
        let error = lastError
        _ = sendStop()
        lastError = error
    }

    private static func start(address: UInt8, read: Bool) -> Bool {
        guard configureDone else { return fail(.notConfigured) }

        let busState = SERCOM1.I2CM.busstate
        if busState == 0 || busState == 3 || (SERCOM1.I2CM.arblost && busState != 1) {
            return fail(.busBusy)
        }

        SERCOM1.I2CM.intflagERROR = true
        SERCOM1.I2CM.addr = (UInt32(address & 0x7F) << 1) | (read ? 1 : 0)

        if read {
            guard waitUntil({ SERCOM1.I2CM.intflagSB || SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR }) else {
                return fail(.timeout)
            }
            if SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR {
                sendStop()
                return failFromStatus(addressPhase: true)
            }
        } else {
            guard waitUntil({ SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR }) else {
                return fail(.timeout)
            }
            if SERCOM1.I2CM.intflagERROR {
                return failFromStatus(addressPhase: true)
            }
        }

        if SERCOM1.I2CM.rxnack { return fail(.addressNack) }
        lastError = .none
        return true
    }

    private static func send(_ byte: UInt8) -> Bool {
        SERCOM1.I2CM.intflagERROR = true
        writeData(byte)

        guard waitUntil({ SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR }) else {
            return fail(.timeout)
        }
        if SERCOM1.I2CM.intflagERROR { return failFromStatus(addressPhase: false) }
        if SERCOM1.I2CM.rxnack { return fail(.dataNack) }

        lastError = .none
        return true
    }

    private static func waitForReadByte() -> Bool {
        guard waitUntil({ SERCOM1.I2CM.intflagSB || SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR }) else {
            return fail(.timeout)
        }
        if SERCOM1.I2CM.intflagMB || SERCOM1.I2CM.intflagERROR {
            return failFromStatus(addressPhase: false)
        }
        return true
    }

    private static func failFromStatus(addressPhase: Bool) -> Bool {
        if SERCOM1.I2CM.buserr { return fail(.busError) }
        if SERCOM1.I2CM.arblost { return fail(.arbitrationLost) }
        if SERCOM1.I2CM.rxnack { return fail(addressPhase ? .addressNack : .dataNack) }
        return fail(.busError)
    }

    private static func fail(_ error: TransferError) -> Bool {
        lastError = error
        return false
    }

    private static func enableGenericClocks() {
        PowerManager.gclkClockEnable = true
        PowerManager.sercom1ClockEnable = true
        routeGenericClock(.sercom1Core)
        routeGenericClock(.sercomSlow)
    }

    private static func routeGenericClock(_ peripheral: GenericClockController.PeripheralClockID) {
        _volatileRegisterWriteUInt16(
            GCLK_BASE + 0x02,
            UInt16(
                (UInt32(1) << 14) |
                ((GenericClockController.Generator.generator0.rawValue & 0x0F) << 8) |
                (peripheral.rawValue & 0x3F)
            )
        )
        _ = waitUntil({ !GenericClockController.synchronizationBusy })
    }

    private static func baudValue(for baudrate: UInt32) -> UInt32 {
        let requested = baudrate == 0 ? defaultBaudrate : baudrate
        let riseTimeCorrection = ((clockFrequency / 1_000_000) * riseTimeNanoseconds) / 2_000
        let raw = clockFrequency / (2 * requested)
        let value = raw > (5 + riseTimeCorrection) ? raw - 5 - riseTimeCorrection : 0
        return value > 255 ? 255 : value
    }

    private static func writeData(_ byte: UInt8) {
        _volatileRegisterWriteUInt8(dataRegisterAddress, byte)
    }

    private static func readData() -> UInt8 {
        _volatileRegisterReadUInt8(dataRegisterAddress)
    }

    private static func waitUntil(
        _ condition: () -> Bool,
        maxIterations: UInt32 = timeoutIterations
    ) -> Bool {
        var i: UInt32 = 0
        while i < maxIterations {
            if condition() { return true }
            i &+= 1
        }
        return false
    }
}
