package org.cyclops.clientdevbridge.mcadapter;

import com.mojang.blaze3d.systems.RenderSystem;
import net.minecraft.client.Minecraft;

import java.util.Queue;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.function.Supplier;

/**
 * The threading rule, in one place.
 *
 * Every handler that touches game state hops onto the client (render) thread through here and
 * the WebSocket thread awaits the resulting future. Handlers never block the render thread.
 *
 * @author rubensworks
 */
public class ClientThread {

    /**
     * Runs the supplier on the client thread and completes with its value.
     */
    public static <T> CompletableFuture<T> submit(Supplier<T> supplier) {
        return Minecraft.getInstance().submit(supplier);
    }

    /**
     * Runs the action on the client thread and completes with null.
     */
    public static CompletableFuture<Object> run(Runnable action) {
        return Minecraft.getInstance().submit(() -> {
            action.run();
            return (Object) null;
        });
    }

    /**
     * Runs the supplier on the client thread once a frame has been rendered after this call.
     *
     * {@code Minecraft#runTick} drains its scheduled tasks <em>before</em> rendering, so a task
     * submitted now observes the framebuffer of the previous frame. Waiting for a frame to be
     * rendered first is what makes a screenshot reflect the input that preceded it -- above all
     * {@code screenshot --mouse}, which moves the pointer and captures in one request.
     *
     * Submitting twice does not wait for a frame, which is what this used to do. A task scheduled
     * while another is running joins the drain already in progress, and the drain runs until the
     * queue is empty, so both hops and the capture all ran before the frame they were meant to
     * wait for. Every capture showed the hover state of wherever the pointer had been before.
     */
    public static <T> CompletableFuture<T> submitAfterFrame(Supplier<T> supplier) {
        CompletableFuture<T> result = new CompletableFuture<>();
        Runnable task = () -> {
            try {
                result.complete(supplier.get());
            } catch (Throwable e) {
                result.completeExceptionally(e);
            }
        };
        // Registered from the client thread, which is also the render thread: the per-frame hook
        // may be a GPU command.
        Minecraft.getInstance().execute(() -> queueAfterNextFrame(task));
        return result;
    }

    /**
     * Queues the task for the first drain after a frame that starts after this call.
     *
     * The fenced-task queue is the per-frame hook: {@code Minecraft#renderFrame} runs it between
     * extracting the frame's state and rendering it, outside the task queue, once the GPU has
     * caught up with the fence. The task is queued from there, so the drain that runs it comes
     * after that frame has rendered. {@code schedule} rather than {@code submit} or
     * {@code execute}: inside a frame no task is running, so both of those would run it on the
     * spot, before the render. Must be called on the render thread, since the fence is a GPU
     * command.
     */
    private static void queueAfterNextFrame(Runnable task) {
        RenderSystem.queueFencedTask(() -> Minecraft.getInstance().schedule(task));
    }

    public static boolean isOnClientThread() {
        return Minecraft.getInstance().isSameThread();
    }

    /**
     * Actions waiting to be run from the client tick rather than from the task queue.
     */
    private static final Queue<Runnable> TICK_ACTIONS = new ConcurrentLinkedQueue<>();
    private static boolean drainingTickActions;

    /**
     * Runs an action from inside {@code Minecraft#tick} instead of from the scheduled-task queue.
     *
     * This exists for the handful of vanilla methods that block the client thread and pump
     * {@code runTick} while they wait — loading a world, and disconnecting from one.
     * {@code Minecraft} is a {@link net.minecraft.util.thread.ReentrantBlockableEventLoop}, which
     * deliberately refuses to run scheduled tasks while it is already inside one. So a blocking
     * load started from {@link #submit} waits forever for callbacks that are themselves scheduled
     * tasks — most visibly the resource-reload overlay's completion, which is what clears
     * {@code Minecraft#overlay} and lets {@code doWorldLoad} finish.
     *
     * Running from the tick hook means the reentrant depth is zero, exactly as it is when the
     * player clicks "Create New World", so the nested {@code runTick} calls drain tasks normally.
     */
    public static CompletableFuture<Object> runOnTick(Runnable action) {
        CompletableFuture<Object> future = new CompletableFuture<>();
        TICK_ACTIONS.add(() -> {
            try {
                action.run();
                future.complete(null);
            } catch (Throwable e) {
                future.completeExceptionally(e);
            }
        });
        return future;
    }

    /**
     * Drains the queued tick actions. Called from the client tick hook, before the tick clock
     * advances, and guarded against the re-entrant ticks a blocking load produces.
     */
    public static void drainTickActions() {
        if (drainingTickActions) {
            return;
        }
        drainingTickActions = true;
        try {
            Runnable action;
            while ((action = TICK_ACTIONS.poll()) != null) {
                action.run();
            }
        } finally {
            drainingTickActions = false;
        }
    }

}
