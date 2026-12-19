CC = arm-linux-gnueabihf-gcc
CFLAGS = -std=gnu11 -O2 -fno-stack-protector -fPIC -D_DEFAULT_SOURCE -march=armv7-a -mfpu=neon -mfloat-abi=hard
inkpad.so: src/main.c xovi.c xovi.h
	$(CC) $(CFLAGS) -shared -o $@ src/main.c xovi.c -ldl -lpthread -lm
xovi.c xovi.h &: inkpad.xovi
	python3 ../xovi/util/xovigen.py -o xovi.c -H xovi.h inkpad.xovi
clean:
	rm -f inkpad.so xovi.c xovi.h
