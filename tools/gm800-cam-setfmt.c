/*
 * gm800-cam-setfmt — GM800 HI846 + rkisp(ISP_V21) 整条 V4L2 subdev 链路分辨率切换工具
 *
 * 背景：飞牛/主线 Linux 无完整 media-ctl 流程时，HI846 默认停在 640x480，上层应用只能拉伸。
 * rkisp ISP_V21 的 source pad 尺寸由 isp_sd->out_crop 决定，而 out_crop 只在
 * VIDIOC_SUBDEV_S_SELECTION(V4L2_SEL_TGT_CROP) 时更新（见 isp/rkisp.c rkisp_isp_sd_set_selection）。
 * 因此切换原生分辨率必须按以下顺序（在任何 video0 STREAMON 之前执行）：
 *   1. hi846 pad0 S_FMT (mbus 0x300e, WxH)
 *   2. rkisp-isp-subdev pad0(SINK) S_FMT (mbus 0x300e, WxH)
 *   3. rkisp-isp-subdev pad0(SINK) S_SELECTION(CROP, 0,0,WxH)  -> 同步更新 out_crop
 *   4. rkisp-isp-subdev pad2(SOURCE_PATH) S_FMT (沿用 G_FMT code, WxH)
 *
 * 用法：gm800-cam-setfmt [W H]   （不带参数仅查看当前 subdev 状态）
 * 编译：aarch64-linux-gnu-gcc -O2 -static -o gm800-cam-setfmt gm800-cam-setfmt.c
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <linux/videodev2.h>
#include <linux/v4l2-subdev.h>

static int open_subdev_by_name(const char *key, char *out, size_t outsz)
{
    for (int i = 0; i < 32; i++) {
        char p[128], nm[128] = {0};
        snprintf(p, sizeof(p), "/sys/class/video4linux/v4l-subdev%d/name", i);
        FILE *fp = fopen(p, "r");
        if (!fp) continue;
        if (!fgets(nm, sizeof(nm), fp)) { fclose(fp); continue; }
        fclose(fp);
        if (strstr(nm, key)) {
            snprintf(out, outsz, "/dev/v4l-subdev%d", i);
            return 1;
        }
    }
    return 0;
}

static int get_fmt(int fd, unsigned int pad, struct v4l2_subdev_format *f)
{
    memset(f, 0, sizeof(*f));
    f->which = V4L2_SUBDEV_FORMAT_ACTIVE;
    f->pad = pad;
    return ioctl(fd, VIDIOC_SUBDEV_G_FMT, f);
}

static void show(const char *tag, int fd, unsigned int pad)
{
    struct v4l2_subdev_format f;
    if (get_fmt(fd, pad, &f) == 0)
        printf("[%s] pad%u: %ux%u code=0x%x\n", tag, pad, f.format.width, f.format.height, f.format.code);
    else
        printf("[%s] pad%u: (none)\n", tag, pad);
}

int main(int argc, char **argv)
{
    char hi[64], isp[64];
    if (!open_subdev_by_name("hi846", hi, sizeof(hi))) { fprintf(stderr, "hi846 subdev not found\n"); return 1; }
    if (!open_subdev_by_name("isp-subdev", isp, sizeof(isp))) { fprintf(stderr, "isp subdev not found\n"); return 1; }

    int hfd = open(hi, O_RDWR);
    int sfd = open(isp, O_RDWR);
    if (hfd < 0 || sfd < 0) { perror("open subdev"); return 1; }

    printf("hi=%s isp=%s\n", hi, isp);
    show("before hi", hfd, 0);
    show("before isp sink", sfd, 0);
    show("before isp src", sfd, 2);

    if (argc >= 3) {
        int w = atoi(argv[1]), h = atoi(argv[2]);
        struct v4l2_subdev_format f;
        struct v4l2_subdev_selection sel;

        memset(&f, 0, sizeof(f));
        f.which = V4L2_SUBDEV_FORMAT_ACTIVE; f.pad = 0;
        f.format.width = w; f.format.height = h;
        f.format.code = MEDIA_BUS_FMT_SBGGR10_1X10;
        f.format.field = V4L2_FIELD_NONE;
        if (ioctl(hfd, VIDIOC_SUBDEV_S_FMT, &f)) { perror("S_FMT hi"); return 1; }

        memset(&f, 0, sizeof(f));
        f.which = V4L2_SUBDEV_FORMAT_ACTIVE; f.pad = 0;
        f.format.width = w; f.format.height = h;
        f.format.code = MEDIA_BUS_FMT_SBGGR10_1X10;
        f.format.field = V4L2_FIELD_NONE;
        if (ioctl(sfd, VIDIOC_SUBDEV_S_FMT, &f)) { perror("S_FMT isp sink"); return 1; }

        memset(&sel, 0, sizeof(sel));
        sel.which = V4L2_SUBDEV_FORMAT_ACTIVE; sel.pad = 0;
        sel.target = V4L2_SEL_TGT_CROP;
        sel.r.left = 0; sel.r.top = 0; sel.r.width = w; sel.r.height = h;
        if (ioctl(sfd, VIDIOC_SUBDEV_S_SELECTION, &sel)) { perror("S_SELECTION isp sink"); return 1; }

        struct v4l2_subdev_format gf;
        unsigned int code = 0x2008;
        if (get_fmt(sfd, 2, &gf) == 0) code = gf.format.code;
        memset(&f, 0, sizeof(f));
        f.which = V4L2_SUBDEV_FORMAT_ACTIVE; f.pad = 2;
        f.format.width = w; f.format.height = h;
        f.format.code = code;
        f.format.field = V4L2_FIELD_NONE;
        if (ioctl(sfd, VIDIOC_SUBDEV_S_FMT, &f)) { perror("S_FMT isp src"); return 1; }
    }

    if (argc >= 6) {
        int exp_v = atoi(argv[3]), gain_v = atoi(argv[4]), dgain_v = atoi(argv[5]);
        struct v4l2_control c;
        struct { unsigned int id; int val; } ctrls[] = {
            { V4L2_CID_DIGITAL_GAIN, dgain_v }, /* sensor MWB 4ch, 4096 = 1.0x */
            { V4L2_CID_ANALOGUE_GAIN, gain_v },
            { V4L2_CID_EXPOSURE, exp_v },
        };
        for (unsigned int i = 0; i < sizeof(ctrls)/sizeof(ctrls[0]); i++) {
            memset(&c, 0, sizeof(c));
            c.id = ctrls[i].id; c.value = ctrls[i].val;
            if (ioctl(hfd, VIDIOC_S_CTRL, &c))
                printf("[ctrl] S_CTRL id=0x%x val=%d err (%d)\n", ctrls[i].id, ctrls[i].val, c.value);
            else
                printf("[ctrl] id=0x%x = %d OK\n", ctrls[i].id, ctrls[i].val);
        }
    }

    show("after hi", hfd, 0);
    show("after isp sink", sfd, 0);
    show("after isp src", sfd, 2);
    close(hfd);
    close(sfd);
    return 0;
}
